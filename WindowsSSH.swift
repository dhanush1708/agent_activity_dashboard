import Darwin
import Foundation

enum WindowsSSH {
    static func readFeeds() async throws -> [Harness: Result<[Chat], Error>] {
        let feeds = try await reader.read()
        return [
            .openCode: feeds.openCode.result(for: .openCode),
            .antigravity: feeds.antigravity.result(for: .antigravity)
        ]
    }

    static func stopReading() {
        reader.stop()
    }

    static func recover() async throws {
        try Task.checkCancellation()
        guard let path = WindowsConfiguration.current?.dashboardPath else {
            throw Failure(message: "The dashboard path is not configured.")
        }
        let connection = try Connection(command: "python -B -")
        defer { connection.stop() }
        let script = recoveryScript(path: path)
        let data = try await connection.exchange(Data(script.utf8), untilNewline: false, timeout: .seconds(21))
        let outcome = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard outcome == "already listening" || outcome == "started" else {
            throw Failure(message: "Unexpected dashboard recovery response.")
        }
    }

    private static let reader = Reader()

    private struct Feeds: Decodable {
        let openCode: Feed
        let antigravity: Feed
    }

    private struct Feed: Decodable {
        let chats: [RemoteChat]?
        let error: String?

        func result(for harness: Harness) -> Result<[Chat], Error> {
            guard let chats else {
                return .failure(Failure(message: error ?? "Missing \(harness.rawValue) activity."))
            }
            return .success(chats.map { chat in
                let agents = chat.agents.map { row in
                    let usage = OpenCodeUsage(turnTokens: row.turnTokens, sessionTokens: row.sessionTokens,
                                              providerID: row.providerID).labels
                    return Agent(id: row.id, label: row.label, nickname: row.nickname, model: row.model ?? "Unknown",
                                 status: row.working ? .working : .idle, depth: row.depth, usage: usage)
                }
                return Chat(id: chat.id, title: chat.title, agents: agents, harness: harness)
            })
        }
    }

    private struct RemoteChat: Decodable {
        let id: String
        let title: String
        let agents: [RemoteAgent]
    }

    private struct RemoteAgent: Decodable {
        let id: String
        let label: String
        let nickname: String?
        let model: String?
        let working: Bool
        let depth: Int
        let providerID: String?
        let turnTokens: Int64?
        let sessionTokens: Int64?
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { "Windows SSH: \(message)" }
    }

    private final class Reader: @unchecked Sendable {
        private let lock = NSLock()
        private var connection: Connection?
        private var active = false
        private var idleTask: Task<Void, Never>?

        func read() async throws -> Feeds {
            try Task.checkCancellation()
            let (connection, input) = try begin()
            var keepConnection = false
            defer { finish(connection, keep: keepConnection) }
            let data = try await connection.exchange(input, untilNewline: true, timeout: .seconds(8))
            let feeds = try JSONDecoder().decode(Feeds.self, from: data)
            keepConnection = true
            return feeds
        }

        func stop() {
            lock.withLock {
                idleTask?.cancel()
                idleTask = nil
                connection?.stop()
                connection = nil
                active = false
            }
        }

        private func begin() throws -> (Connection, Data) {
            try lock.withLock {
                guard !active else { throw Failure(message: "An activity request is already running.") }
                idleTask?.cancel()
                idleTask = nil
                var input = Data()
                if connection?.isRunning != true {
                    let command = #"python -B -c "import base64,sys; exec(base64.b64decode(sys.stdin.buffer.readline()))""#
                    connection = try Connection(command: command)
                    input.append(Data(readScript.utf8).base64EncodedData())
                    input.append(10)
                }
                guard let connection else { throw Failure(message: "Could not start SSH.") }
                input.append(contentsOf: "read\n".utf8)
                active = true
                return (connection, input)
            }
        }

        private func finish(_ used: Connection, keep: Bool) {
            lock.withLock {
                guard connection === used else { return }
                active = false
                if keep {
                    idleTask = Task { [weak self, weak used] in
                        do { try await Task.sleep(for: .seconds(12)) } catch { return }
                        if let used { self?.expire(used) }
                    }
                } else {
                    used.stop()
                    connection = nil
                }
            }
        }

        private func expire(_ used: Connection) {
            lock.withLock {
                guard !Task.isCancelled, !active, connection === used else { return }
                used.finishInput()
                connection = nil
                idleTask = nil
            }
        }
    }

    private final class Connection: @unchecked Sendable {
        private let process = Process()
        private let writer: FileHandle
        private let outputFD: Int32
        private let errorFD: Int32

        var isRunning: Bool { process.isRunning }

        init(command: String) throws {
            guard let configuration = WindowsConfiguration.current, let user = configuration.user else {
                throw Failure(message: "The SSH host and user must be configured.")
            }
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = [
                "-F", "/dev/null", "-T",
                "-o", "BatchMode=yes",
                "-o", "StrictHostKeyChecking=yes",
                "-o", "HostKeyAlias=\(configuration.hostKeyAlias)",
                "-o", "ConnectTimeout=4",
                "-o", "ServerAliveInterval=2",
                "-o", "ServerAliveCountMax=2",
                "-o", "LogLevel=ERROR",
                "-l", user, "--", configuration.host, command
            ]

            let input = Pipe()
            let output = Pipe()
            let errors = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = errors
            writer = input.fileHandleForWriting
            outputFD = output.fileHandleForReading.fileDescriptor
            errorFD = errors.fileHandleForReading.fileDescriptor

            for fd in [writer.fileDescriptor, outputFD, errorFD] {
                guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else {
                    throw Failure(message: "Could not configure SSH pipes.")
                }
            }
            guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw Failure(message: "Could not configure SSH input.")
            }

            try process.run()
        }

        func stop() {
            if process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
            }
        }

        func finishInput() {
            try? writer.close()
        }

        func exchange(_ source: Data, untilNewline: Bool, timeout: Duration) async throws -> Data {
            var sent = 0
            var stdout = Data()
            var stderr = Data()
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)

            // Nonblocking pipes keep cancellation and the deadline independent of SSH I/O.
            while true {
                try Task.checkCancellation()
                guard clock.now < deadline else { throw Failure(message: "Request timed out.") }
                if sent < source.count {
                    let written = source.withUnsafeBytes { buffer in
                        Darwin.write(writer.fileDescriptor, buffer.baseAddress?.advanced(by: sent), buffer.count - sent)
                    }
                    if written > 0 {
                        sent += written
                    } else if written < 0 {
                        switch errno {
                        case EINTR, EAGAIN: break
                        case EPIPE: sent = source.count
                        default: throw Failure(message: "Could not send the request.")
                        }
                    }
                    if sent == source.count && !untilNewline { finishInput() }
                }
                try drain(outputFD, into: &stdout)
                try drain(errorFD, into: &stderr)
                if untilNewline && stdout.last == 10 { return stdout }

                if !process.isRunning {
                    try drain(outputFD, into: &stdout)
                    try drain(errorFD, into: &stderr)
                    guard process.terminationStatus == 0, !untilNewline || stdout.last == 10 else {
                        let lines = String(decoding: stderr, as: UTF8.self).split(whereSeparator: \.isNewline)
                        let detail = lines.last.map { String($0.prefix(240)) } ?? "SSH closed before sending a response."
                        throw Failure(message: detail)
                    }
                    return stdout
                }
                try await Task.sleep(for: .milliseconds(40))
            }
        }

        private func drain(_ fd: Int32, into data: inout Data) throws {
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    guard data.count + count <= 4 * 1024 * 1024 else {
                        throw Failure(message: "Response exceeded the size limit.")
                    }
                    data.append(contentsOf: buffer.prefix(count))
                } else if count == 0 || errno == EAGAIN {
                    return
                } else if errno != EINTR {
                    throw Failure(message: "Could not read the response.")
                }
            }
        }
    }

    private static let readScript = #"""
import json
import os
from pathlib import Path
import sqlite3
import sys
import time
from contextlib import closing
from uuid import UUID


def connect(path):
    wal = Path(str(path) + "-wal")
    shm = Path(str(path) + "-shm")
    if wal.exists():
        if not shm.exists():
            raise OSError("The live database is missing its SQLite shared memory file.")
        uri = path.as_uri() + "?mode=ro"
    else:
        uri = path.as_uri() + "?mode=ro&immutable=1"
    connection = sqlite3.connect(uri, uri=True, timeout=0.15)
    connection.row_factory = sqlite3.Row
    return closing(connection)


def group(rows, prefix):
    rows = list(rows)
    ids = {row["id"] for row in rows}
    children = {}
    roots = []
    for row in rows:
        if row["parent"] in ids:
            children.setdefault(row["parent"], []).append(row)
        else:
            roots.append(row)
    roots.sort(key=lambda row: row["id"])
    roots.sort(key=lambda row: row["updated"], reverse=True)
    chats = []
    for root in roots:
        agents = []
        stack = [(root, 0)]
        while stack:
            row, depth = stack.pop()
            label = (row["title"] or row["agent"] or "Sub-agent") if depth else "Root agent"
            agents.append(dict(
                id=prefix + row["id"], label=label,
                nickname=row["agent"] if depth and row["agent"] != label else None,
                model=row["model"], working=bool(row["working"]), depth=depth,
                providerID=row["provider_id"],
                turnTokens=row["turn_tokens"], sessionTokens=row["session_tokens"],
            ))
            stack.extend((child, depth + 1) for child in reversed(children.get(row["id"], [])))
        chats.append(dict(id=prefix + root["id"], title=root["title"] or "Untitled chat", agents=agents))
    return chats


def model_fields(value):
    if not value or not value.startswith("{"):
        return value, None
    try:
        fields = json.loads(value)
    except ValueError:
        return None, None
    if not isinstance(fields, dict):
        return None, None
    return fields.get("id") or fields.get("modelID"), fields.get("providerID")


def open_code_query(db):
    def columns(table):
        return {row["name"] for row in db.execute(f"PRAGMA table_info({table})")}

    names = columns("session_v2")
    modern = bool(names)
    table, messages = ("session_v2", "session_message") if modern else ("session", "message")
    if not modern:
        names = columns(table)
    if not names:
        raise OSError("The OpenCode session table is missing.")

    def column(name, qualifier="s"):
        return f"{qualifier}.{name}" if name in names else "NULL"

    order = "seq DESC" if modern else "time_created DESC, id DESC"
    role = "m.type" if modern else "json_extract(m.data, '$.role')"
    user_role = "u.type" if modern else "json_extract(u.data, '$.role')"
    valid = f"{column('time_archived')} IS NULL AND {column('time_suspended')} IS NULL"
    params = ()
    if {"time_busy", "time_idle"} <= names:
        working = f"""
            SELECT s.id, s.time_busy FROM {table} s
            WHERE {valid} AND s.time_busy > COALESCE(s.time_idle, 0)
        """
    else:
        # Older OpenCode versions leave interrupted messages in the database.
        cutoff = int((time.time() - 600) * 1000)
        params = (cutoff, cutoff)
        working = f"""
            SELECT s.id, (
                SELECT u.time_created FROM {messages} u
                WHERE u.session_id = s.id AND {user_role} = 'user' ORDER BY {order} LIMIT 1
            )
            FROM {table} s JOIN {messages} m ON m.id = (
                SELECT id FROM {messages} WHERE session_id = s.id ORDER BY {order} LIMIT 1
            )
            WHERE {valid} AND s.time_updated >= ? AND m.time_updated >= ?
                AND {role} = 'assistant'
                AND json_extract(m.data, '$.time.completed') IS NULL
                AND json_extract(m.data, '$.error') IS NULL
        """

    counters = ("input", "output", "reasoning", "cache_read", "cache_write")
    session_tokens = " + ".join(f"COALESCE({column('tokens_' + counter)}, 0)" for counter in counters)
    fields = ("input", "output", "reasoning", "cache.read", "cache.write")
    message_tokens = " + ".join(f"COALESCE(json_extract(m.data, '$.tokens.{field}'), 0)" for field in fields)
    usage_type = f"{role} IN ('assistant', 'compaction')" if modern else f"{role} = 'assistant'"
    model = column("model")
    if not modern:
        message_tokens = f"COALESCE(json_extract(m.data, '$.tokens.total'), {message_tokens})"
        model = f"""COALESCE({model}, (
            SELECT COALESCE(json_extract(m.data, '$.modelID'), json_extract(m.data, '$.model.modelID'))
            FROM {messages} m WHERE m.session_id = s.id ORDER BY {order} LIMIT 1
        ))"""

    sql = f"""
        WITH RECURSIVE working(id, started) AS (
            {working}
        ), visible(id) AS (
            SELECT id FROM working
            UNION
            SELECT parent.id FROM visible v
            JOIN {table} child ON child.id = v.id
            JOIN {table} parent ON parent.id = child.parent_id
            WHERE {column("time_archived", "parent")} IS NULL
        )
        SELECT s.id, s.parent_id AS parent, s.title, {column("agent")} AS agent, {model} AS model,
            s.time_updated AS updated, w.id IS NOT NULL AS working, {session_tokens} AS session_tokens,
            CASE WHEN w.started IS NOT NULL THEN (
                SELECT SUM({message_tokens}) FROM {messages} m
                WHERE m.session_id = s.id AND m.time_created >= w.started
                    AND {usage_type} AND json_type(m.data, '$.tokens') = 'object'
            ) END AS turn_tokens
        FROM visible v JOIN {table} s ON s.id = v.id
        LEFT JOIN working w ON w.id = v.id
        ORDER BY s.time_created, s.id
    """
    for record in db.execute(sql, params):
        row = dict(record)
        row["model"], row["provider_id"] = model_fields(row["model"])
        yield row


def read_open_code():
    home = Path.home()
    data_home = Path(os.environ.get("XDG_DATA_HOME", ""))
    if not data_home.is_absolute():
        data_home = home / ".local" / "share"
    path = data_home / "opencode" / "opencode.db"
    if not path.is_file():
        return []
    with connect(path) as db:
        return group(open_code_query(db), "opencode/")


def varint(data, offset):
    value = 0
    for shift in range(0, 64, 7):
        if offset >= len(data):
            break
        byte = data[offset]
        offset += 1
        if shift == 63 and byte > 1:
            break
        value |= (byte & 127) << shift
        if byte < 128:
            return value, offset
    raise ValueError("Invalid protobuf varint")


def proto_fields(blob):
    data = memoryview(blob)
    offset = 0
    while offset < len(data):
        tag, offset = varint(data, offset)
        number, wire = divmod(tag, 8)
        if wire == 0:
            value, offset = varint(data, offset)
            yield number, value
            continue
        if wire == 2:
            length, offset = varint(data, offset)
        elif wire == 1:
            length = 8
        elif wire == 5:
            length = 4
        else:
            raise ValueError("Invalid protobuf field")
        end = offset + length
        if end > len(data):
            raise ValueError("Incomplete protobuf field")
        if wire == 2:
            yield number, data[offset:end]
        offset = end


def generation_metadata(blob):
    # CortexStepGeneratorMetadata contains a packed list of step indices and chat metadata.
    latest_step, chat = -1, None
    for number, value in proto_fields(blob):
        if number == 1 and isinstance(value, memoryview):
            chat = value
        if number == 2:
            if isinstance(value, int):
                latest_step = max(latest_step, value)
            else:
                offset = 0
                while offset < len(value):
                    step, offset = varint(value, offset)
                    latest_step = max(latest_step, step)
    return latest_step, chat


def chat_metadata(chat):
    model = display = None
    tokens = 0
    for number, value in proto_fields(chat):
        if not isinstance(value, memoryview):
            continue
        if number == 4:
            # ModelUsageStats reports input, output, cache write and cache read counts.
            tokens += sum(value for key, value in proto_fields(value) if key in (2, 3, 4, 5) and isinstance(value, int))
        elif number == 19:
            model = bytes(value).decode("utf-8", errors="replace")
        elif number == 21:
            display = bytes(value).decode("utf-8", errors="replace")
    return display or model, tokens


antigravity_cache = {}


def antigravity_usage(row, database, updated_cache):
    try:
        UUID(row["id"])
    except (ValueError, TypeError, AttributeError):
        return None, None
    path = database.parent / "conversations" / (row["id"] + ".db")
    wal = Path(str(path) + "-wal")
    boundary = row["boundary"]
    try:
        stamps = tuple((stat.st_mtime_ns, stat.st_size) if stat else None
                       for stat in (path.stat(), wal.stat() if wal.is_file() else None))
        key = (boundary, stamps)
        cached = antigravity_cache.get(path)
        if cached and cached[0] == key:
            updated_cache[path] = cached
            return cached[1]
        model, tokens = None, 0
        with connect(path) as db:
            for (blob,) in db.execute("SELECT data FROM gen_metadata ORDER BY idx DESC"):
                if not blob:
                    continue
                try:
                    step, chat = generation_metadata(blob)
                    if boundary >= 0 and step >= 0 and step <= boundary:
                        break
                    if chat is not None and (boundary < 0 or step >= 0):
                        generation_model, generation_tokens = chat_metadata(chat)
                        model = model or generation_model
                        tokens += generation_tokens
                except ValueError:
                    continue
        usage = model, tokens if 0 < tokens < (1 << 63) else None
        updated_cache[path] = key, usage
        return usage
    except (OSError, sqlite3.Error):
        return None, None


def read_antigravity():
    working = ("CASCADE_RUN_STATUS_RUNNING", "CASCADE_RUN_STATUS_BUSY", "CASCADE_RUN_STATUS_CANCELING")
    sql = """
        WITH RECURSIVE state AS (
            SELECT conversation_id AS id, parent_conversation_id AS parent, title, agent_name AS agent,
                last_modified_time AS updated, status IN (?, ?, ?) AS working, not_fully_idle AS waiting,
                last_user_input_step_index AS boundary
            FROM conversation_summaries WHERE NOT killed
        ), visible(id) AS (
            SELECT id FROM state WHERE working OR waiting
            UNION
            SELECT parent.id FROM visible v
            JOIN state child ON child.id = v.id
            JOIN state parent ON parent.id = child.parent
        )
        SELECT state.* FROM visible JOIN state USING (id)
    """
    rows = {}
    updated_cache = {}
    first_error = None
    successful = False
    for source in ("antigravity", "antigravity-cli"):
        path = Path.home() / ".gemini" / source / "conversation_summaries.db"
        if not path.is_file():
            continue
        try:
            with connect(path) as db:
                for row in db.execute(sql, working):
                    if row["id"] not in rows or row["updated"] > rows[row["id"]][0]["updated"]:
                        rows[row["id"]] = row, path
                successful = True
        except (OSError, sqlite3.Error) as error:
            first_error = first_error or error
    if not successful and first_error:
        raise first_error

    visible = []
    for record, path in sorted(rows.values(), key=lambda item: (item[0]["updated"], item[0]["id"]), reverse=True):
        row = dict(record)
        row["model"], row["turn_tokens"] = antigravity_usage(row, path, updated_cache)
        row["provider_id"] = row["session_tokens"] = None
        visible.append(row)
    antigravity_cache.clear()
    antigravity_cache.update(updated_cache)
    return group(visible, "antigravity/")


def feed(reader):
    try:
        return dict(chats=reader())
    except (OSError, sqlite3.Error) as error:
        return dict(error=str(error))


for command in sys.stdin.buffer:
    if command.strip() == b"read":
        print(json.dumps(dict(openCode=feed(read_open_code), antigravity=feed(read_antigravity))), flush=True)
"""#

    private static func recoveryScript(path: String) -> String {
        let encodedPath = Data(path.utf8).base64EncodedString()
        return #"""
import base64
from contextlib import closing
import ctypes
from ctypes import wintypes
from http.client import HTTPConnection
import os
from pathlib import Path
import socket
import subprocess
import sys
import time


HOST = "127.0.0.1"
PORT = 47863


def listening():
    try:
        with socket.create_connection((HOST, PORT), 4):
            return True
    except ConnectionRefusedError:
        return False


def launch(script):
    def literal(value):
        return "'" + str(value).replace("'", "''") + "'"

    command = subprocess.list2cmdline([sys.executable, "-B", str(script)])
    powershell = (
        "$ErrorActionPreference = 'Stop'; "
        "$r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{"
        f"CommandLine={literal(command)}; CurrentDirectory={literal(script.parent)}"
        "}; "
        "if ($r.ReturnValue -ne 0) { throw ('Win32_Process.Create returned ' + $r.ReturnValue) }"
    )
    encoded = base64.b64encode(powershell.encode("utf-16-le")).decode("ascii")
    exe = Path(os.environ["SystemRoot"]) / "System32" / "WindowsPowerShell" / "v1.0" / "powershell.exe"
    result = subprocess.run([str(exe), "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded],
                            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=7)
    if result.returncode:
        raise OSError(result.stderr.strip() or "Windows could not start the dashboard.")


def recover():
    if listening():
        return "already listening"
    script = Path.home() / base64.b64decode("\#(encodedPath)").decode("utf-8")
    if not script.is_file():
        raise OSError("The dashboard script does not exist.")

    launch(script)
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        try:
            with closing(HTTPConnection(HOST, PORT, timeout=0.5)) as connection:
                connection.request("GET", "/")
                response = connection.getresponse()
                if response.status == 200 and response.getheader("Server", "").strip() == "CodexAgentDashboard/1":
                    response.read()
                    return "started"
        except (ConnectionRefusedError, TimeoutError):
            pass
        time.sleep(0.2)
    raise OSError("The dashboard did not respond on its loopback port after startup.")


def guarded_recovery():
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.CreateMutexW.argtypes = (ctypes.c_void_p, wintypes.BOOL, wintypes.LPCWSTR)
    kernel.CreateMutexW.restype = wintypes.HANDLE
    kernel.WaitForSingleObject.argtypes = (wintypes.HANDLE, wintypes.DWORD)
    kernel.WaitForSingleObject.restype = wintypes.DWORD
    kernel.ReleaseMutex.argtypes = (wintypes.HANDLE,)
    kernel.CloseHandle.argtypes = (wintypes.HANDLE,)
    lock = kernel.CreateMutexW(None, False, "Local\\CodexActivity.DashboardRecovery.47863")
    if not lock:
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        if kernel.WaitForSingleObject(lock, 2000) not in (0, 0x80):
            raise OSError("Another dashboard recovery is in progress.")
        try:
            return recover()
        finally:
            kernel.ReleaseMutex(lock)
    finally:
        kernel.CloseHandle(lock)


try:
    print(guarded_recovery())
except (OSError, subprocess.TimeoutExpired) as error:
    raise SystemExit(str(error))
"""#
    }
}
