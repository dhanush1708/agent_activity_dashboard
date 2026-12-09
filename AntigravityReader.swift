import Foundation
import SQLite3

actor AntigravityReader {
    private let home: URL
    private var details: [URL: CachedUsage] = [:]

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini")) {
        self.home = home
    }

    func read() throws -> [Chat] {
        var conversations: [String: Conversation] = [:]
        var firstError: Error?
        var successfulStores = 0
        for name in ["antigravity", "antigravity-cli"] {
            try Task.checkCancellation()
            let folder = home.appendingPathComponent(name, isDirectory: true)
            let database = folder.appendingPathComponent("conversation_summaries.db")
            guard FileManager.default.fileExists(atPath: database.path) else { continue }
            do {
                for row in try Self.readConversations(database, folder: folder) {
                    if conversations[row.id].map({ $0.updated >= row.updated }) ?? false { continue }
                    conversations[row.id] = row
                }
                successfulStores += 1
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if successfulStores == 0, let firstError { throw firstError }

        let children = Dictionary(grouping: conversations.values, by: \.parent)
        var visited = Set<String>()
        var usedDetails = Set<URL>()
        func agents(for row: Conversation, depth: Int) throws -> [Agent] {
            try Task.checkCancellation()
            guard visited.insert(row.id).inserted else { return [] }
            let label = depth == 0 ? "Root agent" : (row.name.isEmpty ? "Sub-agent" : row.name)
            let usage = try modelUsage(for: row, used: &usedDetails)
            let tokens = usage.tokens > 0 ? ["Current turn: \(usage.tokens.formatted()) tokens"] : []
            var result = [Agent(id: row.id, label: label, nickname: nil, model: usage.model ?? "Unknown",
                                status: row.working ? .working : .idle, depth: depth, usage: tokens)]
            for child in (children[row.id] ?? []).sorted(by: { $0.updated > $1.updated }) {
                result += try agents(for: child, depth: depth + 1)
            }
            return result
        }

        let roots = conversations.values.filter { row in
            row.parent.flatMap { conversations[$0] } == nil
        }.sorted { $0.updated > $1.updated }
        let chats = try roots.map { root in
            Chat(id: root.id, title: root.title, agents: try agents(for: root, depth: 0), harness: .antigravity)
        }
        details = details.filter { usedDetails.contains($0.key) }
        return chats
    }

    private struct Conversation {
        let id: String
        let title: String
        let parent: String?
        let name: String
        let working: Bool
        let updated: String
        let turnBoundary: Int
        let folder: URL
    }

    private static let workingStatuses = """
        ('CASCADE_RUN_STATUS_RUNNING', 'CASCADE_RUN_STATUS_BUSY', 'CASCADE_RUN_STATUS_CANCELING')
        """

    private static func readConversations(_ database: URL, folder: URL) throws -> [Conversation] {
        try withDatabase(database) { connection in
            let query = """
                WITH RECURSIVE active(id) AS (
                    SELECT conversation_id FROM conversation_summaries
                    WHERE killed = 0 AND (not_fully_idle <> 0 OR status IN \(workingStatuses))
                    UNION
                    SELECT row.parent_conversation_id FROM conversation_summaries row
                    JOIN active ON row.conversation_id = active.id
                    WHERE row.parent_conversation_id <> ''
                )
                SELECT row.conversation_id, row.title, row.parent_conversation_id, row.agent_name,
                       row.status IN \(workingStatuses), row.last_modified_time, row.last_user_input_step_index
                FROM conversation_summaries row JOIN active ON row.conversation_id = active.id
                WHERE row.killed = 0
                """
            var rows: [Conversation] = []
            try forEachRow(connection, query) { row in
                guard let id = text(row, 0) else { return true }
                rows.append(Conversation(id: id, title: text(row, 1) ?? "Untitled chat", parent: text(row, 2),
                                         name: text(row, 3) ?? "", working: sqlite3_column_int(row, 4) != 0,
                                         updated: text(row, 5) ?? "", turnBoundary: Int(sqlite3_column_int64(row, 6)),
                                         folder: folder))
                return true
            }
            return rows
        }
    }

    private struct Usage {
        var model: String?
        var tokens: UInt64 = 0
    }

    private struct CachedUsage {
        let boundary: Int
        let database: FileStamp
        let wal: FileStamp?
        let usage: Usage
    }

    private struct FileStamp: Equatable {
        let modified: Date
        let size: UInt64

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let modified = attributes[.modificationDate] as? Date,
                  let size = attributes[.size] as? NSNumber else { return nil }
            self.modified = modified
            self.size = size.uint64Value
        }
    }

    private func modelUsage(for row: Conversation, used: inout Set<URL>) throws -> Usage {
        guard UUID(uuidString: row.id) != nil else { return Usage() }
        let database = row.folder.appendingPathComponent("conversations").appendingPathComponent(row.id + ".db")
        guard let stamp = FileStamp(database) else { return Usage() }
        let wal = FileStamp(Self.walURL(database))
        used.insert(database)
        if let cached = details[database], cached.boundary == row.turnBoundary,
           cached.database == stamp, cached.wal == wal {
            return cached.usage
        }
        do {
            let usage = try Self.withDatabase(database) { connection in
                var usage = Usage()
                try Self.forEachRow(connection, "SELECT data FROM gen_metadata ORDER BY idx DESC") { statement in
                    let bytes = sqlite3_column_bytes(statement, 0)
                    guard bytes > 0, let pointer = sqlite3_column_blob(statement, 0) else { return true }
                    let blob = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: pointer),
                                    count: Int(bytes), deallocator: .none)
                    var record = Proto(blob)
                    var latestStep: UInt64?
                    var chat: Data?
                    // CortexStepGeneratorMetadata stores step_indices and chat_model.
                    while let field = record.next() {
                        if field.number == 1 { chat = field.data }
                        if field.number == 2 {
                            if let index = field.value { latestStep = max(latestStep ?? 0, index) }
                            if let data = field.data {
                                var packed = Proto(data)
                                while let index = packed.varint() { latestStep = max(latestStep ?? 0, index) }
                            }
                        }
                    }
                    if row.turnBoundary >= 0 {
                        guard let latestStep else { return true }
                        guard latestStep > UInt64(row.turnBoundary) else { return false }
                    }
                    guard let chat else { return true }
                    var chatMetadata = Proto(chat)
                    var display: String?
                    var model: String?
                    while let field = chatMetadata.next() {
                        guard let data = field.data else { continue }
                        switch field.number {
                        case 4:
                            var tokens = Proto(data)
                            while let count = tokens.next() {
                                if (2...5).contains(count.number), let value = count.value,
                                   value <= UInt64.max - usage.tokens {
                                    usage.tokens += value
                                }
                            }
                        case 19: model = String(data: data, encoding: .utf8)
                        case 21: display = String(data: data, encoding: .utf8)
                        default: break
                        }
                    }
                    usage.model = usage.model ?? [display, model].compactMap { $0 }.first { !$0.isEmpty }
                    return true
                }
                return usage
            }
            details[database] = CachedUsage(boundary: row.turnBoundary, database: stamp, wal: wal, usage: usage)
            return usage
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Summaries remain available while a trajectory is first created or replaced.
            return Usage()
        }
    }

    // Read just the relevant protobuf fields and skip prompts, tool outputs and other trajectory data.
    private struct Proto {
        struct Field {
            let number: UInt64
            var value: UInt64?
            var data: Data?
        }

        let bytes: Data
        private var index: Data.Index

        init(_ bytes: Data) {
            self.bytes = bytes
            index = bytes.startIndex
        }

        mutating func varint() -> UInt64? {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard index < bytes.endIndex else { return nil }
                let byte = bytes[index]
                index += 1
                guard shift < 63 || byte <= 1 else { return nil }
                value |= UInt64(byte & 127) << shift
                if byte < 128 { return value }
            }
            return nil
        }

        mutating func next() -> Field? {
            guard let tag = varint(), tag > 0 else { return nil }
            var field = Field(number: tag >> 3)
            let length: Int
            switch tag & 7 {
            case 0:
                guard let value = varint() else { return nil }
                field.value = value
                return field
            case 1: length = 8
            case 2:
                guard let count = varint(), let size = Int(exactly: count) else { return nil }
                length = size
            case 5: length = 4
            default: return nil
            }
            guard length <= bytes.endIndex - index else { return nil }
            if tag & 7 == 2 { field.data = bytes[index..<(index + length)] }
            index += length
            return field
        }
    }

    private struct DatabaseError: LocalizedError {
        let code: Int32
        let message: String
        var errorDescription: String? { "Antigravity activity database: \(message)" }
    }

    private static func walURL(_ url: URL) -> URL { URL(fileURLWithPath: url.path + "-wal") }

    private static func withDatabase<Result>(_ url: URL, _ read: (OpaquePointer) throws -> Result) throws -> Result {
        func open(_ suffix: String) throws -> Result {
            var connection: OpaquePointer?
            let result = sqlite3_open_v2(url.absoluteString + suffix, &connection, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
            defer { sqlite3_close(connection) }
            guard result == SQLITE_OK, let connection else {
                throw DatabaseError(code: result, message: String(cString: sqlite3_errstr(result)))
            }
            sqlite3_busy_timeout(connection, 150)
            return try read(connection)
        }
        do {
            return try open("?mode=ro")
        } catch let error as DatabaseError where error.code == SQLITE_CANTOPEN &&
            !FileManager.default.fileExists(atPath: walURL(url).path) {
            // A closed WAL database can lack the shared-memory files required by normal read-only mode.
            return try open("?mode=ro&immutable=1")
        }
    }

    private static func forEachRow(_ connection: OpaquePointer, _ query: String,
                                   _ consume: (OpaquePointer) throws -> Bool) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        func check(_ result: Int32, expecting: Int32) throws {
            guard result == expecting else {
                throw DatabaseError(code: result, message: String(cString: sqlite3_errmsg(connection)))
            }
        }
        try check(sqlite3_prepare_v2(connection, query, -1, &statement, nil), expecting: SQLITE_OK)
        guard let statement else { return }
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            try Task.checkCancellation()
            if try !consume(statement) { return }
            status = sqlite3_step(statement)
        }
        try check(status, expecting: SQLITE_DONE)
    }

    private static func text(_ row: OpaquePointer, _ index: Int32) -> String? {
        guard let value = sqlite3_column_text(row, index), value.pointee != 0 else { return nil }
        return String(cString: value)
    }
}
