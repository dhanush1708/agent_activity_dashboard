"""Read-only Codex activity feed for the Windows user running this process."""

from collections import defaultdict
from contextlib import closing
from dataclasses import dataclass, field
from datetime import UTC, datetime
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from ipaddress import ip_address, ip_network
import json
import os
from pathlib import Path
import re
import sqlite3
from threading import Lock


HOST = "127.0.0.1"
PORT = 47863
ALLOWLIST = Path(__file__).resolve().with_name("allowed-peers.txt")
TAILSCALE_NETWORKS = (ip_network("100.64.0.0/10"), ip_network("fd7a:115c:a1e0::/48"))
TAILSCALE_HOST = re.compile(r"(?:[a-z0-9-]+\.){2}ts\.net(?::[0-9]{1,5})?")
LOCAL_HOSTS = {HOST, f"{HOST}:{PORT}", "localhost", f"localhost:{PORT}"}
MAX_RECORD = 1024 * 1024

QUERY = """
    WITH RECURSIVE active_ancestors(id) AS (
        SELECT turn.thread_id
        FROM thread_turns turn
        WHERE turn.status = 'inProgress'
          AND turn.rollout_ordinal = (
              SELECT MAX(newer.rollout_ordinal)
              FROM thread_turns newer WHERE newer.thread_id = turn.thread_id
          )
        UNION
        SELECT edge.parent_thread_id
        FROM active_ancestors ancestor
        JOIN state.thread_spawn_edges edge ON edge.child_thread_id = ancestor.id
        WHERE edge.status = 'open'
    ), tree(id, parent) AS (
        SELECT ancestor.id, NULL
        FROM active_ancestors ancestor
        JOIN state.threads thread ON thread.id = ancestor.id
        WHERE thread.archived = 0
          AND COALESCE(thread.thread_source, '') <> 'subagent'
          AND NOT EXISTS (
              SELECT 1 FROM state.thread_spawn_edges edge WHERE edge.child_thread_id = ancestor.id
          )
        UNION
        SELECT edge.child_thread_id, edge.parent_thread_id
        FROM tree
        JOIN state.thread_spawn_edges edge ON edge.parent_thread_id = tree.id
        JOIN state.threads child ON child.id = edge.child_thread_id
        WHERE edge.status = 'open' AND child.archived = 0
    )
    SELECT thread.id, tree.parent,
           COALESCE(NULLIF(thread.name, ''), NULLIF(thread.title, ''), 'Untitled chat') AS title,
           thread.rollout_path, thread.agent_path, thread.agent_role,
           thread.agent_nickname, thread.model, COALESCE(thread.updated_at_ms, 0) AS updated,
           turn.turn_id, turn.root_turn_id, turn.status,
           turn.rollout_byte_offset, turn.rollout_end_byte_offset
    FROM tree
    JOIN state.threads thread ON thread.id = tree.id
    LEFT JOIN thread_turns turn ON turn.thread_id = thread.id
        AND turn.rollout_ordinal = (
            SELECT MAX(last.rollout_ordinal) FROM thread_turns last WHERE last.thread_id = thread.id
        )
    ORDER BY thread.created_at_ms, thread.id
"""


@dataclass
class Rollout:
    offset: int
    discarding_line: bool = False
    observed_turn: bool = False
    finished: bool = False
    model: str | None = None
    tokens: int | None = None
    waits: set[str] = field(default_factory=set)

    def consume(self, line, turn):
        try:
            event = json.loads(line)
        except (ValueError, RecursionError):
            return
        if not isinstance(event, dict) or not isinstance(payload := event.get("payload"), dict):
            return

        kind = event.get("type")
        payload_kind = payload.get("type")
        matches_turn = payload.get("turn_id") == turn
        if kind in ("token_usage_record", "turn_context") and matches_turn:
            self.observed_turn = True
            model = payload.get("model")
            if isinstance(model, str) and model:
                self.model = model
            usage = payload.get("turn_token_usage")
            if kind == "token_usage_record" and isinstance(usage, dict):
                tokens = usage.get("total_tokens")
                if type(tokens) is int and 0 <= tokens <= 2**63 - 1:
                    self.tokens = tokens
        elif kind == "event_msg":
            if payload_kind == "task_started":
                self.observed_turn = matches_turn
            elif matches_turn and payload_kind in ("task_complete", "turn_aborted"):
                self.finished = True
        elif kind == "response_item" and self.observed_turn and not self.finished:
            call = payload.get("call_id")
            if isinstance(call, str):
                if payload_kind == "function_call_output":
                    self.waits.discard(call)
                elif payload_kind == "function_call" and payload.get("name") in (
                    "wait_agent", "request_user_input"
                ):
                    self.waits.add(call)

    def read(self, log, turn, limit):
        log.seek(self.offset)
        while self.offset < limit:
            size = min(limit - self.offset, MAX_RECORD)
            line = log.readline(size)
            if not line:
                break
            if line.endswith(b"\n"):
                if not self.discarding_line:
                    self.consume(line, turn)
                self.discarding_line = False
            elif self.discarding_line or len(line) == MAX_RECORD:
                self.discarding_line = True
            else:
                # A writer may still be appending the last line.
                break
            self.offset += len(line)


class Store:
    def __init__(self, home):
        self.home = home.resolve()
        self.rollouts = {}
        self.lock = Lock()

    def rows(self):
        history = self.home / "thread_history_1.sqlite"
        state = self.home / "state_5.sqlite"
        if not history.exists() and not state.exists():
            return []
        with closing(sqlite3.connect(history.as_uri() + "?mode=ro", uri=True, timeout=0.15)) as db:
            db.execute("PRAGMA query_only = ON")
            db.execute("ATTACH DATABASE ? AS state", (state.as_uri() + "?mode=ro",))
            db.row_factory = sqlite3.Row
            return db.execute(QUERY).fetchall()

    def rollout(self, row, current_rollouts):
        start, end = row["rollout_byte_offset"], row["rollout_end_byte_offset"]
        if start is None or start < 0 or (end is not None and end < start):
            return None
        path = Path(row["rollout_path"])
        if not path.is_absolute() or not path.name.startswith("rollout-") or path.suffix != ".jsonl":
            return None
        if os.name == "nt" and not re.fullmatch(r"[A-Za-z]:", path.drive):
            return None
        turn = row["turn_id"]
        key = (row["id"], path, turn, start)
        rollout = self.rollouts.get(key) or Rollout(start)
        try:
            if path.is_file():
                with path.open("rb") as log:
                    size = log.seek(0, os.SEEK_END)
                    if size < rollout.offset:
                        rollout = Rollout(start)
                    rollout.read(log, turn, size if end is None else min(size, end))
        except OSError:
            # Codex may rotate a rollout between the database read and opening the file.
            pass
        current_rollouts[key] = rollout
        return rollout

    def feed(self):
        with self.lock:
            children = defaultdict(list)
            for row in self.rows():
                children[row["parent"]].append(row)

            current_rollouts = {}

            def node(row, root_turn):
                working = row["status"] == "inProgress"
                status = "working" if working else "idle"
                model, tokens = row["model"], None
                if row["turn_id"] and (
                    working or (root_turn and root_turn in (row["turn_id"], row["root_turn_id"]))
                ):
                    activity = self.rollout(row, current_rollouts)
                    if activity is not None:
                        model, tokens = activity.model or model, activity.tokens
                        if activity.finished:
                            status = "idle"
                        elif working and activity.waits:
                            status = "waiting"

                agents = [
                    child_node for child in children[row["id"]]
                    if (child_node := node(child, root_turn)) is not None
                ]
                if status == "idle" and not agents:
                    return None
                root = row["parent"] is None
                role_path = (row["agent_path"] or "").rstrip("/")
                return {
                    "id": row["id"],
                    "title": row["title"] if root else None,
                    "kind": "codex" if root else "agent",
                    "status": status,
                    "taskName": role_path.rsplit("/", 1)[-1] or row["agent_role"],
                    "name": row["agent_nickname"],
                    "model": model,
                    "tokens": tokens,
                    "agents": agents,
                }

            roots = sorted(children[None], key=lambda row: row["updated"], reverse=True)
            chats = [chat for root in roots if (chat := node(root, root["turn_id"])) is not None]
            self.rollouts = current_rollouts
            return {"updatedAt": datetime.now(UTC).isoformat(timespec="milliseconds"), "chats": chats}


def single_header(headers, name):
    values = headers.get_all(name, [])
    return values[0].strip() if len(values) == 1 else ""


def allowed_request(peer, headers, allowlist):
    # Only direct local clients and Tailscale's HTTP reverse proxy should reach this listener.
    # Serve replaces the forwarded address and clears client-supplied identity headers.
    if peer != HOST:
        return False
    names = {name.lower().replace("_", "-") for name in headers.keys()}
    if "tailscale-funnel-request" in names:
        return False
    host = single_header(headers, "Host").lower()
    forwarded = any(
        name == "forwarded" or name.startswith(("x-forwarded-", "tailscale-")) for name in names
    )
    if not forwarded:
        return host in LOCAL_HOSTS

    login = single_header(headers, "Tailscale-User-Login")
    forwarded_host = single_header(headers, "X-Forwarded-Host").lower()
    if not login or "," in login or not TAILSCALE_HOST.fullmatch(host) or forwarded_host != host:
        return False
    try:
        tail_ip = ip_address(single_header(headers, "X-Forwarded-For"))
        if getattr(tail_ip, "scope_id", None) or not any(tail_ip in network for network in TAILSCALE_NETWORKS):
            return False
        entries = (
            line.partition("#")[0].strip()
            for line in allowlist.read_text(encoding="utf-8-sig").splitlines()
        )
        return tail_ip in {ip_address(entry) for entry in entries if entry}
    except (OSError, ValueError):
        return False


INDEX = b"""<!doctype html>
<html lang="en">
<meta charset="utf-8">
<title>Codex activity</title>
<h1>Codex activity</h1>
<a href="/api/activity">View activity feed</a>
</html>
"""


class DashboardHandler(BaseHTTPRequestHandler):
    def version_string(self):
        return "CodexAgentDashboard/1"

    def log_message(self, _format, *_args):
        pass

    def respond(self, code, content_type, body):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        plain = "text/plain; charset=utf-8"
        if not allowed_request(self.client_address[0], self.headers, self.server.allowlist):
            self.respond(HTTPStatus.FORBIDDEN, plain, b"Forbidden\n")
        elif self.path == "/":
            self.respond(HTTPStatus.OK, "text/html; charset=utf-8", INDEX)
        elif self.path == "/api/activity":
            try:
                feed = self.server.store.feed()
            except (OSError, sqlite3.Error):
                self.respond(HTTPStatus.SERVICE_UNAVAILABLE, plain, b"Codex activity is unavailable.\n")
                return
            self.respond(HTTPStatus.OK, "application/json", json.dumps(feed).encode("utf-8"))
        else:
            self.respond(HTTPStatus.NOT_FOUND, plain, b"Not found\n")


class DashboardServer(ThreadingHTTPServer):
    def __init__(self, address, store, allowlist=ALLOWLIST):
        self.store = store
        self.allowlist = allowlist
        super().__init__(address, DashboardHandler)

    def get_request(self):
        connection, peer = super().get_request()
        connection.settimeout(5)
        return connection, peer


def main():
    home = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex").expanduser()
    with DashboardServer((HOST, PORT), Store(home)) as server:
        print(f"Codex activity at http://{HOST}:{PORT}", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
