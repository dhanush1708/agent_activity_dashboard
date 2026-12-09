import Foundation
import SQLite3

actor MacReader {
    private let home: URL
    private var rollouts: [String: Rollout] = [:]

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")) {
        self.home = home
    }

    func read() throws -> [Chat] {
        try Task.checkCancellation()
        let rows = try readThreads()
        let children = Dictionary(grouping: rows, by: \.parent)
        let roots = (children[nil] ?? []).sorted { $0.updated > $1.updated }
        var usedRollouts = Set<String>()

        var completed: [Agent] = []
        func agentList(_ row: ThreadRow, depth: Int) throws -> [Agent] {
            try Task.checkCancellation()
            var status: Agent.Status = row.status == "inProgress" ? .working : (row.status == "completed" ? .completed : .idle)
            var model = row.model
            var usage: [String] = []

            if let turn = row.turn, let start = row.start,
               status == .working {
                usedRollouts.insert(row.id)
                var rollout = rollouts[row.id] ?? Rollout(path: row.path, turn: turn, start: start)
                if rollout.path != row.path || rollout.turn != turn || rollout.start != start {
                    rollout = Rollout(path: row.path, turn: turn, start: start)
                }
                try rollout.read(end: row.end)
                rollouts[row.id] = rollout
                if let terminal = rollout.terminal { status = terminal }
                else if !rollout.waits.isEmpty { status = .waiting }
                model = rollout.model ?? model
                if let total = rollout.total {
                    usage = ["Current turn: \(total.formatted()) tokens"]
                }
            }

            let label = row.parent == nil ? "Root agent" : row.task ?? "Sub-agent"
            let agent = Agent(id: row.id, label: label, nickname: row.nickname,
                              model: model ?? "Unknown", status: status, depth: depth, usage: usage)
            let active = status == .working || status == .waiting
            if status == .completed { completed.append(agent) }
            var result = active ? [agent] : []
            for child in children[row.id] ?? [] {
                result += try agentList(child, depth: active ? depth + 1 : depth)
            }
            return result
        }

        var chats: [Chat] = []
        for root in roots {
            completed.removeAll()
            let agents = try agentList(root, depth: 0)
            guard !agents.isEmpty else { continue }
            chats.append(Chat(id: root.id, title: root.title, agents: agents, completedAgents: completed))
        }
        rollouts = rollouts.filter { usedRollouts.contains($0.key) }
        return chats
    }

    private struct ThreadRow {
        let id: String
        let parent: String?
        let title: String
        let path: String
        let task: String?
        let nickname: String?
        let model: String?
        let updated: Int64
        let turn: String?
        let status: String?
        let start: UInt64?
        let end: UInt64?
    }

    private struct StoreError: LocalizedError {
        let message: String
        var errorDescription: String? { "Codex activity database: \(message)" }
    }

    private func readThreads() throws -> [ThreadRow] {
        var connection: OpaquePointer?
        let history = home.appendingPathComponent("thread_history_1.sqlite")
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        let opened = sqlite3_open_v2(history.path, &connection, flags, nil)
        defer { sqlite3_close(connection) }
        guard opened == SQLITE_OK, let connection else {
            try ActivitySourceMissing.check(history)
            throw StoreError(message: "Could not open local turn history.")
        }
        sqlite3_busy_timeout(connection, 150)

        // An explicit mode=ro also keeps the attached database read-only.
        let state = home.appendingPathComponent("state_5.sqlite")
        let stateURI = state.absoluteString + "?mode=ro"
        let quotedURI = stateURI.replacingOccurrences(of: "'", with: "''")
        let attached = sqlite3_exec(connection, "ATTACH DATABASE '\(quotedURI)' AS state", nil, nil, nil)
        guard attached == SQLITE_OK else {
            try ActivitySourceMissing.check(state)
            throw StoreError(message: String(cString: sqlite3_errmsg(connection)))
        }

        // A crash can leave an older in-progress row after later turns have completed.
        let query = """
            WITH RECURSIVE active_ancestors(id) AS (
                SELECT t.thread_id
                FROM thread_turns t
                WHERE t.status = 'inProgress'
                  AND t.rollout_ordinal = (
                      SELECT MAX(newer.rollout_ordinal)
                      FROM thread_turns newer WHERE newer.thread_id = t.thread_id
                  )
                UNION
                SELECT edge.parent_thread_id
                FROM active_ancestors a
                JOIN state.thread_spawn_edges edge ON edge.child_thread_id = a.id
                WHERE edge.status = 'open'
            ),
            tree(id, parent) AS (
                SELECT a.id, NULL
                FROM active_ancestors a
                JOIN state.threads t ON t.id = a.id
                WHERE t.archived = 0
                  AND NOT EXISTS (SELECT 1 FROM state.thread_spawn_edges e WHERE e.child_thread_id = a.id)
                  AND COALESCE(t.thread_source, '') <> 'subagent'
                UNION ALL
                SELECT e.child_thread_id, e.parent_thread_id
                FROM tree
                JOIN state.thread_spawn_edges e ON e.parent_thread_id = tree.id
                JOIN state.threads child ON child.id = e.child_thread_id
                WHERE e.status = 'open' AND child.archived = 0
            )
            SELECT t.id, tree.parent,
                   COALESCE(NULLIF(t.name, ''), NULLIF(t.title, ''), 'Untitled chat'),
                   t.rollout_path, t.agent_path, t.agent_role, t.agent_nickname, t.model,
                   t.updated_at_ms, turn.turn_id, turn.status,
                   turn.rollout_byte_offset, turn.rollout_end_byte_offset
            FROM tree
            JOIN state.threads t ON t.id = tree.id
            LEFT JOIN thread_turns turn ON turn.thread_id = t.id
                AND turn.rollout_ordinal = (
                    SELECT MAX(last.rollout_ordinal) FROM thread_turns last WHERE last.thread_id = t.id
                )
            ORDER BY t.created_at_ms, t.id
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(connection, query, -1, &statement, nil) == SQLITE_OK else {
            throw StoreError(message: String(cString: sqlite3_errmsg(connection)))
        }

        func value(_ column: Int32) -> String? {
            guard let value = sqlite3_column_text(statement, column) else { return nil }
            let string = String(cString: value)
            return string.isEmpty ? nil : string
        }
        func offset(_ column: Int32) -> UInt64? {
            guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
            return UInt64(exactly: sqlite3_column_int64(statement, column))
        }

        var rows: [ThreadRow] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            try Task.checkCancellation()
            if let id = value(0), let title = value(2), let path = value(3) {
                let task = value(4)?.split(separator: "/").last.map(String.init) ?? value(5)
                rows.append(ThreadRow(id: id, parent: value(1), title: title, path: path, task: task,
                                      nickname: value(6), model: value(7), updated: sqlite3_column_int64(statement, 8),
                                      turn: value(9), status: value(10),
                                      start: offset(11), end: offset(12)))
            }
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else {
            throw StoreError(message: String(cString: sqlite3_errmsg(connection)))
        }
        return rows
    }

    private struct Rollout {
        let path: String
        let turn: String
        let start: UInt64
        var offset: UInt64
        var remainder = Data()
        var model: String?
        var total: Int?
        var waits = Set<String>()
        var observedTurn = false
        var terminal: Agent.Status?

        init(path: String, turn: String, start: UInt64) {
            self.path = path
            self.turn = turn
            self.start = start
            self.offset = start
        }

        mutating func read(end: UInt64?) throws {
            guard end.map({ offset < $0 }) ?? true,
                  let file = FileHandle(forReadingAtPath: path) else { return }
            defer { try? file.close() }
            do {
                let fileSize = try file.seekToEnd()
                if fileSize < offset {
                    self = Rollout(path: path, turn: turn, start: start)
                }
                let limit = min(end ?? fileSize, fileSize)
                guard offset < limit else { return }
                try file.seek(toOffset: offset)
                while offset < limit {
                    try Task.checkCancellation()
                    let count = Int(min(limit - offset, 64 * 1024))
                    guard let chunk = try file.read(upToCount: count), !chunk.isEmpty else { break }
                    offset += UInt64(chunk.count)
                    remainder.append(chunk)
                    if let newline = remainder.lastIndex(of: 10) {
                        for line in remainder[..<newline].split(separator: 10) {
                            consume(line)
                        }
                        remainder = Data(remainder[(newline + 1)...])
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A rollout can rotate while the projection still points at the old path.
                return
            }
        }

        private static let markers = [
            "\"token_usage_record\"", "\"turn_context\"", "\"task_started\"", "\"task_complete\"", "\"turn_aborted\"",
            "\"wait_agent\"", "\"request_user_input\"", "\"function_call_output\""
        ].map { Data($0.utf8) }

        private mutating func consume(_ line: Data) {
            guard Self.markers.contains(where: { line.range(of: $0) != nil }),
                  let record = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let type = record["type"] as? String,
                  let payload = record["payload"] as? [String: Any] else { return }

            switch type {
            case "token_usage_record" where payload["turn_id"] as? String == turn:
                observedTurn = true
                let usage = payload["turn_token_usage"] as? [String: Any]
                total = usage?["total_tokens"] as? Int ?? total
                model = payload["model"] as? String ?? model
            case "turn_context" where payload["turn_id"] as? String == turn:
                observedTurn = true
                model = payload["model"] as? String ?? model
            case "event_msg":
                guard let eventTurn = payload["turn_id"] as? String else { return }
                let event = payload["type"] as? String
                if event == "task_started" {
                    observedTurn = eventTurn == turn
                } else if eventTurn == turn && (event == "task_complete" || event == "turn_aborted") {
                    terminal = event == "task_complete" ? .completed : .idle
                }
            case "response_item" where observedTurn && terminal == nil:
                guard let item = payload["type"] as? String,
                      let id = payload["call_id"] as? String else { return }
                if item == "function_call_output" {
                    waits.remove(id)
                } else if item == "function_call",
                          let name = payload["name"] as? String,
                          ["wait_agent", "request_user_input"].contains(name) {
                    waits.insert(id)
                }
            default:
                break
            }
        }
    }
}
