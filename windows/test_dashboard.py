from contextlib import closing
from datetime import datetime
from email.message import Message
from http.client import HTTPConnection
import json
from pathlib import Path
import sqlite3
from tempfile import TemporaryDirectory
from threading import Thread
import unittest

from dashboard import DashboardServer, HOST, PORT, Store, allowed_request


def record(kind, **payload):
    return json.dumps({"type": kind, "payload": payload}).encode("utf-8") + b"\n"


class StoreTest(unittest.TestCase):
    def setUp(self):
        self.temp = TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name)
        self.store = Store(self.home)
        self.state = sqlite3.connect(self.home / "state_5.sqlite")
        self.addCleanup(self.state.close)
        self.state.executescript("""
            CREATE TABLE threads (
                id TEXT PRIMARY KEY, archived INTEGER, thread_source TEXT, name TEXT, title TEXT,
                rollout_path TEXT, agent_path TEXT, agent_role TEXT, agent_nickname TEXT,
                model TEXT, created_at_ms INTEGER, updated_at_ms INTEGER
            );
            CREATE TABLE thread_spawn_edges (
                parent_thread_id TEXT, child_thread_id TEXT PRIMARY KEY, status TEXT
            );
        """)
        self.history = sqlite3.connect(self.home / "thread_history_1.sqlite")
        self.addCleanup(self.history.close)
        self.history.execute("""
            CREATE TABLE thread_turns (
                thread_id TEXT, turn_id TEXT, rollout_ordinal INTEGER, status TEXT, root_turn_id TEXT,
                rollout_byte_offset INTEGER, rollout_end_byte_offset INTEGER
            )
        """)

    def thread(self, key, parent=None, archived=0, edge="open"):
        path = self.home / f"rollout-{key}.jsonl"
        self.state.execute(
            "INSERT INTO threads VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 0)",
            (
                key, archived, "subagent" if parent else "user",
                "Renamed chat" if key == "root" else None, f"Title of {key}", str(path),
                "/root/check_input" if key == "child" else None, None,
                "Reviewer" if key == "child" else None, "state-model",
            ),
        )
        if parent:
            self.state.execute("INSERT INTO thread_spawn_edges VALUES (?, ?, ?)", (parent, key, edge))
        self.state.commit()
        return path

    def turn(self, key, status="inProgress", ordinal=1, start=0, end=None):
        turn_id = f"{key}-{ordinal}"
        self.history.execute(
            "INSERT INTO thread_turns VALUES (?, ?, ?, ?, ?, ?, ?)",
            (key, turn_id, ordinal, status, "root-1", start, end),
        )
        self.history.commit()
        return turn_id

    def test_working_child_with_idle_parent_and_waiting_update(self):
        self.thread("root")
        self.turn("root", "completed")
        path = self.thread("child", "root")
        prefix = record("token_usage_record", turn_id="old", turn_token_usage={"total_tokens": 999})
        turn = self.turn("child", start=len(prefix))
        path.write_bytes(
            prefix
            + record("turn_context", turn_id=turn, model="turn-model")
            + record("token_usage_record", turn_id=turn, turn_token_usage={"total_tokens": 1729})
            + record("response_item", type="function_call", call_id="wait", name="wait_agent")
        )

        feed = self.store.feed()
        self.assertIsNotNone(datetime.fromisoformat(feed["updatedAt"]).utcoffset())
        root, = feed["chats"]
        self.assertEqual((root["id"], root["title"], root["status"]), ("root", "Renamed chat", "idle"))
        child, = root["agents"]
        self.assertEqual(child["taskName"], "check_input")
        self.assertEqual(child["name"], "Reviewer")
        self.assertEqual((child["status"], child["model"], child["tokens"]), ("waiting", "turn-model", 1729))

        finished_wait = record("response_item", type="function_call_output", call_id="wait")
        with path.open("ab") as log:
            log.write(finished_wait[:-1])
        self.assertEqual(self.store.feed()["chats"][0]["agents"][0]["status"], "waiting")
        with path.open("ab") as log:
            log.write(finished_wait[-1:])
        self.assertEqual(self.store.feed()["chats"][0]["agents"][0]["status"], "working")
        with path.open("ab") as log:
            log.write(record("event_msg", type="task_complete", turn_id=turn))
        self.assertEqual(self.store.feed()["chats"], [])

    def test_latest_turn_and_open_unarchived_edges_only(self):
        self.thread("root")
        self.turn("root")
        self.thread("stale")
        self.turn("stale")
        self.turn("stale", "completed", ordinal=2)
        self.thread("closed", "root", edge="closed")
        self.turn("closed")
        self.thread("archived", "root", archived=1)
        self.turn("archived")
        self.thread("inactive", "root")
        self.turn("inactive", "completed")

        root, = self.store.feed()["chats"]
        self.assertEqual(root["id"], "root")
        self.assertEqual(root["status"], "working")
        self.assertIsNone(root["tokens"])
        self.assertEqual(root["agents"], [])

    def test_rollout_end_offset_and_large_record(self):
        path = self.thread("root")
        line = b"x" * (1024 * 1024 + 1) + b"\n"
        line += record("turn_context", turn_id="root-1", model="within-turn")
        turn = self.turn("root", end=len(line))
        path.write_bytes(line + record("event_msg", type="turn_aborted", turn_id=turn))
        root, = self.store.feed()["chats"]
        self.assertEqual((root["status"], root["model"]), ("working", "within-turn"))


class RequestTest(unittest.TestCase):
    def setUp(self):
        self.temp = TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name)
        self.allowlist = self.home / "allowed-peers.txt"
        host = "windows.example.ts.net:47864"
        self.serve = {
            "Host": host,
            "X-Forwarded-Host": host,
            "X-Forwarded-For": "100.64.0.10",
            "Tailscale-User-Login": "reader@example.test",
        }

    def allowed(self, headers, peer=HOST, extra=()):
        message = Message()
        for name, value in [*headers.items(), *extra]:
            message[name] = value
        return allowed_request(peer, message, self.allowlist)

    def test_local_and_untrusted_proxy_requests(self):
        local = {"Host": f"{HOST}:{PORT}"}
        self.assertTrue(self.allowed(local))
        self.assertFalse(self.allowed(local, peer="192.0.2.1"))
        self.assertFalse(self.allowed({"Host": self.serve["Host"]}))
        self.assertFalse(self.allowed(local | {"X-Forwarded-For": self.serve["X-Forwarded-For"]}))
        self.assertFalse(self.allowed(self.serve))
        self.assertFalse(self.allowed(local, extra=[("Host", "other.example.test")]))

    def test_authorized_peer_and_funnel_rejection(self):
        self.allowlist.write_text(
            "\ufeff# Mac peers\n100.64.0.10 # IPv4\nfd7a:115c:a1e0::10\n", encoding="utf-8"
        )
        self.assertTrue(self.allowed(self.serve))
        self.assertTrue(self.allowed(self.serve | {"X-Forwarded-For": "fd7a:115c:a1e0:0:0:0:0:10"}))
        self.assertFalse(self.allowed(self.serve | {"Tailscale-Funnel-Request": "?1"}))
        self.assertFalse(self.allowed(self.serve | {"Tailscale_Funnel_Request": "?1"}))
        self.assertFalse(self.allowed(self.serve | {"X-Forwarded-For": "100.64.0.11"}))
        self.assertFalse(self.allowed(self.serve | {"X-Forwarded-For": "100.64.0.10, 100.64.0.11"}))
        self.assertFalse(self.allowed(self.serve | {"Tailscale-User-Login": ""}))
        self.assertFalse(self.allowed(self.serve | {"X-Forwarded-Host": "other.example.ts.net"}))
        self.assertFalse(self.allowed(self.serve, extra=[("X-Forwarded-For", "100.64.0.10")]))
        self.allowlist.write_text("100.64.0.10/32\n", encoding="utf-8")
        self.assertFalse(self.allowed(self.serve))

    def test_http_routes_and_recovery_header(self):
        with DashboardServer((HOST, 0), Store(self.home), self.allowlist) as server:
            worker = Thread(target=server.serve_forever)
            worker.start()
            try:
                with closing(HTTPConnection(HOST, server.server_port, timeout=3)) as http:
                    local = {"Host": f"{HOST}:{PORT}"}
                    http.request("GET", "/", headers=local)
                    response = http.getresponse()
                    self.assertEqual(response.status, 200)
                    self.assertEqual(response.getheader("Server"), "CodexAgentDashboard/1")
                    response.read()

                    http.request("GET", "/api/activity", headers=local)
                    response = http.getresponse()
                    self.assertEqual(response.status, 200)
                    self.assertEqual(response.getheader("Cache-Control"), "no-store")
                    self.assertEqual(json.load(response)["chats"], [])

                    http.request("GET", "/api/activity", headers=self.serve)
                    response = http.getresponse()
                    self.assertEqual(response.status, 403)
                    response.read()

                    http.request("GET", "/invalid", headers=local)
                    response = http.getresponse()
                    self.assertEqual(response.status, 404)
                    response.read()

                    http.request("POST", "/api/activity", headers=local)
                    response = http.getresponse()
                    self.assertEqual(response.status, 501)
                    response.read()
            finally:
                server.shutdown()
                worker.join()


if __name__ == "__main__":
    unittest.main()
