import Foundation
import SQLite3

struct OpenCodeUsage: Sendable {
    let turnTokens: Int64?
    let sessionTokens: Int64?
    let providerID: String?

    init(turnTokens: Int64?, sessionTokens: Int64?, providerID: String? = nil) {
        self.turnTokens = turnTokens
        self.sessionTokens = sessionTokens
        self.providerID = providerID
    }

    var labels: [String] {
        var labels: [String] = []
        if providerID == "opencode-go" {
            labels.append("OpenCode Go")
        }
        if let turnTokens, turnTokens > 0 {
            labels.append("Current turn: \(turnTokens.formatted()) tokens")
        }
        if let sessionTokens, sessionTokens > 0 {
            labels.append("Session total: \(sessionTokens.formatted()) tokens")
        }
        return labels
    }
}

actor OpenCodeReader {
    private let database: URL

    init(database: URL? = nil) {
        let dataHome = ProcessInfo.processInfo.environment["XDG_DATA_HOME"].flatMap {
            $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil
        } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share")
        self.database = database ?? dataHome.appendingPathComponent("opencode/opencode.db")
    }

    func read() throws -> [Chat] {
        try Task.checkCancellation()
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        guard sqlite3_open_v2(database.path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let connection else {
            try ActivitySourceMissing.check(database)
            throw StoreError(message: "Could not open the local session database.")
        }
        sqlite3_busy_timeout(connection, 150)

        let modernColumns = try columns("session_v2", in: connection)
        let modern = !modernColumns.isEmpty
        let table = modern ? "session_v2" : "session"
        let sessionColumns = try modern ? modernColumns : columns(table, in: connection)
        guard !sessionColumns.isEmpty else {
            throw StoreError(message: "The session table is missing.")
        }

        let rows = try readSessions(in: connection, table: table, columns: sessionColumns, modern: modern)
        let ids = Set(rows.map(\.id))
        let children = Dictionary(grouping: rows, by: \.parent)
        let roots = rows.filter { $0.parent.map { !ids.contains($0) } ?? true }.sorted {
            $0.updated == $1.updated ? $0.id < $1.id : $0.updated > $1.updated
        }

        return try roots.map { root in
            var agents: [Agent] = []
            func append(_ row: Session, depth: Int) throws {
                try Task.checkCancellation()
                let label = depth == 0 ? "Root agent" : row.title ?? row.agent ?? "Sub-agent"
                let nickname = depth > 0 && row.agent != label ? row.agent : nil
                agents.append(Agent(id: row.id, label: label, nickname: nickname,
                                    model: row.model ?? "Unknown", status: row.working ? .working : .idle,
                                    depth: depth, usage: row.usage.labels))
                for child in children[row.id] ?? [] {
                    try append(child, depth: depth + 1)
                }
            }
            try append(root, depth: 0)
            return Chat(id: root.id, title: root.title ?? "Untitled chat", agents: agents, harness: .openCode)
        }
    }

    private struct Session {
        let id: String
        let parent: String?
        let title: String?
        let agent: String?
        let model: String?
        let updated: Int64
        let working: Bool
        let usage: OpenCodeUsage
    }

    private struct StoreError: LocalizedError {
        let message: String
        var errorDescription: String? { "OpenCode activity database: \(message)" }
    }

    private func columns(_ table: String, in connection: OpaquePointer) throws -> Set<String> {
        var result = Set<String>()
        try query("PRAGMA table_info(\(table))", in: connection) { statement in
            if let name = value(statement, 1) { result.insert(name) }
        }
        return result
    }

    private func readSessions(in connection: OpaquePointer, table: String, columns: Set<String>,
                              modern: Bool) throws -> [Session] {
        func column(_ name: String, on qualifier: String = "s") -> String {
            columns.contains(name) ? "\(qualifier).\(name)" : "NULL"
        }

        let messages = modern ? "session_message" : "message"
        let role = modern ? "m.type" : "json_extract(m.data, '$.role')"
        let userRole = modern ? "u.type" : "json_extract(u.data, '$.role')"
        let messageOrder = modern ? "seq DESC" : "time_created DESC, id DESC"
        let validSession = """
            \(column("time_archived")) IS NULL AND \(column("time_suspended")) IS NULL
            """
        let hasStatus = columns.contains("time_busy") && columns.contains("time_idle")
        let working: String
        if hasStatus {
            // OpenCode 2.4.5 stamps time_suspended at, or one millisecond after, time_busy when a
            // foreground run starts, while time_idle stays NULL until the run completes. A plain
            // "time_suspended IS NULL" filter therefore hides every active session. Accept such a
            // near-start suspension marker while busy remains authoritative; a genuine suspension
            // is stamped well after busy, and a killed run stops receiving time_updated.
            let cutoff = Int64(Date().addingTimeInterval(-600).timeIntervalSince1970 * 1_000)
            let validModern = """
                \(column("time_archived")) IS NULL AND (
                    \(column("time_suspended")) IS NULL
                        OR (\(column("time_suspended")) <= \(column("time_busy")) + 1
                            AND \(column("time_updated")) >= \(cutoff))
                )
                """
            working = """
                SELECT s.id, s.time_busy
                FROM \(table) s
                WHERE \(validModern) AND s.time_busy > COALESCE(s.time_idle, 0)
                """
        } else {
            // Older OpenCode versions leave interrupted messages in the database. A recent
            // incomplete assistant message is the available activity signal for those versions.
            let cutoff = Int64(Date().addingTimeInterval(-600).timeIntervalSince1970 * 1_000)
            working = """
                SELECT s.id, (
                    SELECT u.time_created FROM \(messages) u
                    WHERE u.session_id = s.id AND \(userRole) = 'user'
                    ORDER BY \(messageOrder) LIMIT 1
                )
                FROM \(table) s
                JOIN \(messages) m ON m.id = (
                    SELECT id FROM \(messages)
                    WHERE session_id = s.id
                    ORDER BY \(messageOrder) LIMIT 1
                )
                WHERE \(validSession) AND s.time_updated >= \(cutoff)
                    AND m.time_updated >= \(cutoff) AND \(role) = 'assistant'
                    AND json_extract(m.data, '$.time.completed') IS NULL
                    AND json_extract(m.data, '$.error') IS NULL
                """
        }

        let usageColumns = ["tokens_input", "tokens_output", "tokens_reasoning",
                            "tokens_cache_read", "tokens_cache_write"]
        let sessionTokens = usageColumns.map { "COALESCE(\(column($0)), 0)" }.joined(separator: " + ")
        let tokenFields = ["input", "output", "reasoning", "cache.read", "cache.write"]
        let usageParts = tokenFields.map { "COALESCE(json_extract(m.data, '$.tokens.\($0)'), 0)" }
            .joined(separator: " + ")
        let messageTokens = modern ? usageParts : "COALESCE(json_extract(m.data, '$.tokens.total'), \(usageParts))"
        let usageMessages = modern ? "\(role) IN ('assistant', 'compaction')" : "\(role) = 'assistant'"
        let model = modern ? column("model") : """
            COALESCE(\(column("model")), (
                SELECT json_object(
                    'id', COALESCE(json_extract(m.data, '$.modelID'), json_extract(m.data, '$.model.modelID')),
                    'providerID', COALESCE(json_extract(m.data, '$.providerID'), json_extract(m.data, '$.model.providerID'))
                )
                FROM message m WHERE m.session_id = s.id ORDER BY \(messageOrder) LIMIT 1
            ))
            """
        let sql = """
            WITH RECURSIVE working(id, started) AS (
                \(working)
            ), visible(id) AS (
                SELECT id FROM working
                UNION
                SELECT parent.id FROM visible v
                JOIN \(table) child ON child.id = v.id
                JOIN \(table) parent ON parent.id = child.parent_id
                WHERE \(column("time_archived", on: "parent")) IS NULL
            )
            SELECT s.id, s.parent_id, s.title, \(column("agent")), \(model), s.time_updated,
                w.id IS NOT NULL, \(sessionTokens),
                CASE WHEN w.started IS NOT NULL THEN (
                    SELECT SUM(\(messageTokens)) FROM \(messages) m
                    WHERE m.session_id = s.id AND m.time_created >= w.started
                        AND \(usageMessages) AND json_type(m.data, '$.tokens') = 'object'
                ) END
            FROM visible v JOIN \(table) s ON s.id = v.id
            LEFT JOIN working w ON w.id = v.id
            ORDER BY s.time_created, s.id
            """
        var sessions: [Session] = []
        try query(sql, in: connection) { statement in
            guard let id = value(statement, 0) else { return }
            let model = modelInfo(value(statement, 4))
            let turnTokens = sqlite3_column_type(statement, 8) == SQLITE_NULL
                ? nil : sqlite3_column_int64(statement, 8)
            sessions.append(Session(
                id: id, parent: value(statement, 1), title: value(statement, 2),
                agent: value(statement, 3), model: model.id,
                updated: sqlite3_column_int64(statement, 5), working: sqlite3_column_int(statement, 6) != 0,
                usage: OpenCodeUsage(turnTokens: turnTokens,
                                     sessionTokens: sqlite3_column_int64(statement, 7),
                                     providerID: model.providerID)
            ))
        }
        return sessions
    }

    private func query(_ sql: String, in connection: OpaquePointer,
                       consume: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw StoreError(message: String(cString: sqlite3_errmsg(connection)))
        }
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            try Task.checkCancellation()
            try consume(statement)
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else {
            throw StoreError(message: String(cString: sqlite3_errmsg(connection)))
        }
    }

    private func value(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard let value = sqlite3_column_text(statement, index) else { return nil }
        let text = String(cString: value)
        return text.isEmpty ? nil : text
    }

    private func modelInfo(_ model: String?) -> (id: String?, providerID: String?) {
        guard let model, model.first == "{" else { return (model, nil) }
        let fields = (try? JSONSerialization.jsonObject(with: Data(model.utf8))) as? [String: Any]
        return (fields?["id"] as? String ?? fields?["modelID"] as? String,
                fields?["providerID"] as? String)
    }
}
