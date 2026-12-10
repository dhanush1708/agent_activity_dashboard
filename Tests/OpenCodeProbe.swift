import Foundation
import SQLite3

@main
struct OpenCodeProbe {
    static func main() async throws {
        let arguments = CommandLine.arguments.dropFirst()
        if arguments.first == "--fixtures" {
            try await exerciseFixtures()
            return
        }
        if arguments.first == "--live" {
            try await exerciseLiveStore()
            return
        }

        let checks = max(1, arguments.first.flatMap(Int.init) ?? 1)
        let database = arguments.dropFirst().first.map { URL(fileURLWithPath: $0) }
        let reader = OpenCodeReader(database: database)
        for index in 0..<checks {
            if index > 0 { try await Task.sleep(for: .seconds(3)) }
            let start = ContinuousClock.now
            let chats = try await reader.read()
            print("\(chats.count) active OpenCode chats, read in \(start.duration(to: .now))")
            for chat in chats {
                precondition(chat.harness == .openCode && chat.agents.first?.depth == 0)
                for agent in chat.agents {
                    let indent = String(repeating: "  ", count: agent.depth)
                    let nickname = agent.nickname.map { " (\($0))" } ?? ""
                    let state = agent.status.rawValue
                    print("\(indent)\(agent.label)\(nickname) | \(agent.model) | \(state) | \(agent.usage.joined(separator: " | "))")
                }
            }
        }
    }

    private static func exerciseLiveStore() async throws {
        // Read-only diagnosis of the local store: counts, statuses and timestamps only. Titles,
        // message contents and other stores stay untouched. This mode never fails the suite.
        var connection: OpaquePointer?
        let database = OpenCodeReader.defaultDatabase
        guard sqlite3_open_v2(database.path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let connection else {
            print("OpenCode live store: no readable database at \(database.path)")
            return
        }
        defer { sqlite3_close(connection) }

        var columns: [String] = []
        var metadata: [(label: String, count: Int64, age: Int64?)] = []
        var statement: OpaquePointer?
        let columnSQL = "SELECT name FROM pragma_table_info('session_v2')"
        if sqlite3_prepare_v2(connection, columnSQL, -1, &statement, nil) == SQLITE_OK {
            defer { sqlite3_finalize(statement) }
            while sqlite3_step(statement) == SQLITE_ROW,
                  let text = sqlite3_column_text(statement, 0) {
                columns.append(String(cString: text))
            }
        }
        // One count query per store shape; report-only, no writes, no identifiers or titles.
        let age = "CAST((strftime('%s','now') * 1000 - s.time_updated) / 1000 AS INTEGER)"
        let metadataSQL = """
            SELECT 'sessions', COUNT(*), NULL FROM session_v2
            UNION ALL SELECT 'busy rows newer than idle',
                COUNT(*), (SELECT MIN(\(age)) FROM session_v2 s
                           WHERE s.time_busy > COALESCE(s.time_idle, 0))
            UNION ALL SELECT 'busy rows without a suspension marker',
                COUNT(*), NULL FROM session_v2 s
                WHERE s.time_busy > COALESCE(s.time_idle, 0) AND s.time_suspended IS NULL
            UNION ALL SELECT 'busy rows with a near-start suspension marker',
                COUNT(*), NULL FROM session_v2 s
                WHERE s.time_busy > COALESCE(s.time_idle, 0)
                    AND s.time_suspended <= s.time_busy + 1
            UNION ALL SELECT 'stale busy rows (time_updated older than 10 minutes)',
                COUNT(*), NULL FROM session_v2 s
                WHERE s.time_busy > COALESCE(s.time_idle, 0)
                    AND s.time_updated < (strftime('%s','now') - 600) * 1000
            UNION ALL SELECT 'archived or suspended sessions', COUNT(*), NULL FROM session_v2 s
                WHERE s.time_archived IS NOT NULL OR s.time_suspended IS NOT NULL
            """
        if sqlite3_prepare_v2(connection, metadataSQL, -1, &statement, nil) == SQLITE_OK {
            defer { sqlite3_finalize(statement) }
            while sqlite3_step(statement) == SQLITE_ROW {
                let label = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "?"
                let ageSeconds = sqlite3_column_type(statement, 2) == SQLITE_NULL
                    ? nil : sqlite3_column_int64(statement, 2)
                metadata.append((label, sqlite3_column_int64(statement, 1), ageSeconds))
            }
        }
        print("OpenCode live store: \(database.path)")
        print("  session_v2 columns: \(columns.joined(separator: ", "))")
        for row in metadata {
            let freshest = row.age.map { "; freshest row updated \($0)s ago" } ?? ""
            print("  \(row.label): \(row.count)\(freshest)")
        }

        let processes = ProcessProbe.count()
        print("  OpenCode processes: \(processes >= 0 ? String(processes) : "unknown (process table unreadable)")")
        let gated = (try? await OpenCodeReader().read()) ?? []
        let ungated = (try? await OpenCodeReader(openCodeAlive: { true }).read()) ?? []
        func summary(_ chats: [Chat]) -> String {
            let agents = chats.flatMap(\.agents)
            let working = agents.filter { $0.status == .working }.count
            return "\(chats.count) chats, \(agents.count) agents, \(working) working"
        }
        print("  Ungated read: \(summary(ungated))")
        print("  Gated read (process liveness): \(summary(gated))")
        if ungated.count != gated.count {
            print("  Liveness gate suppressed \(ungated.count - gated.count) phantom chat(s) from exited processes.")
        }
    }

    private static func exerciseFixtures() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let modern = try Fixture(directory.appendingPathComponent("modern.db"))
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let fresh = now - 5_000
        let childBusy = now - 40_000
        try modern.execute("""
            PRAGMA journal_mode = WAL;
            CREATE TABLE session (id TEXT PRIMARY KEY);
            INSERT INTO session VALUES ('root');
            CREATE TABLE session_v2 (
              id TEXT PRIMARY KEY, parent_id TEXT, title TEXT, agent TEXT, model TEXT,
              time_created INTEGER, time_updated INTEGER, time_busy INTEGER, time_idle INTEGER,
              time_archived INTEGER, time_suspended INTEGER, tokens_input INTEGER,
              tokens_output INTEGER, tokens_reasoning INTEGER, tokens_cache_read INTEGER,
              tokens_cache_write INTEGER
            );
            CREATE TABLE session_message (
              id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER,
              time_created INTEGER, time_updated INTEGER, data TEXT
            );
            CREATE INDEX session_message_session_time_created_id_idx
              ON session_message (session_id, time_created, id);
            INSERT INTO session_v2 (id, parent_id, title, agent, model, time_created, time_updated,
              time_busy, time_idle, time_archived, time_suspended, tokens_input, tokens_output,
              tokens_reasoning, tokens_cache_read, tokens_cache_write) VALUES
              ('root', NULL, 'Waiting parent', 'build', '{"id":"root-model","providerID":"opencode-go"}',
               \(now - 7_000), \(now - 6_000), \(now - 7_000), \(now - 6_000), NULL, NULL, 100, 0, 0, 0, 0),
              ('child', 'root', 'Run checks', 'general', '{"id":"child-model","providerID":"openai"}',
               \(childBusy - 1_000), \(fresh), \(childBusy), NULL, NULL, NULL, 100, 10, 5, 40, 3),
              ('grandchild', 'child', NULL, NULL, NULL,
               \(childBusy), \(fresh), \(now - 30_000), NULL, NULL, NULL, 0, 0, 0, 0, 0),
              ('archived', 'root', 'Archived', NULL, NULL,
               \(now - 11_000), \(now - 10_000), \(now - 11_000), NULL, \(now - 10_000), NULL, 0, 0, 0, 0, 0),
              ('suspended', 'root', 'Suspended', NULL, NULL,
               \(now - 61_000), \(fresh), \(now - 60_000), NULL, NULL, \(now - 10_000), 0, 0, 0, 0, 0),
              ('finished', 'root', 'Finished at start', NULL, NULL,
               \(now - 31_000), \(fresh), \(now - 30_000), \(now - 20_000), NULL, NULL, 0, 0, 0, 0, 0),
              ('active', NULL, NULL, 'build', 'plain-model',
               \(now - 51_000), \(fresh), \(now - 50_000), NULL, NULL, NULL, 0, 0, 0, 0, 0),
              ('marker', NULL, 'Foreground GLM run', 'glm', 'plain-model',
               \(now - 51_000), \(fresh), \(now - 50_000), NULL, NULL, \(now - 50_000) + 1, 0, 0, 0, 0, 0),
              ('died', NULL, 'Killed seconds ago', NULL, NULL,
               \(now - 31_000), \(now - 30_000), \(now - 30_000), NULL, NULL, \(now - 30_000) + 1, 0, 0, 0, 0, 0),
              ('unmarked', NULL, 'Stale unmarked busy row', NULL, NULL,
               \(now - 701_000), \(now - 700_000), \(now - 700_000), NULL, NULL, NULL, 0, 0, 0, 0, 0),
              ('fresh-unmarked', NULL, 'Fresh unmarked busy row', NULL, NULL,
               \(now - 31_000), \(fresh), \(now - 30_000), NULL, NULL, NULL, 0, 0, 0, 0, 0),
              ('killed', NULL, 'Killed run', NULL, NULL,
               \(now - 661_000), \(now - 660_000), \(now - 660_000), NULL, NULL, \(now - 660_000) + 1, 0, 0, 0, 0, 0);
            INSERT INTO session_message VALUES
              ('m1', 'child', 'assistant', 1, \(childBusy - 1_000), \(childBusy - 1_000), '{"tokens":{"input":100}}'),
              ('m2', 'child', 'assistant', 2, \(childBusy), \(childBusy), '{"tokens":{"input":7,"output":3,"reasoning":5,"cache":{"read":3,"write":2}}}'),
              ('m3', 'child', 'compaction', 3, \(childBusy + 10_000), \(childBusy + 10_000), '{"tokens":{"input":9,"output":2}}'),
              ('m4', 'child', 'user', 4, \(childBusy + 20_000), \(childBusy + 20_000), '{"tokens":{"input":500}}');
            """)
        let reader = OpenCodeReader(database: modern.url, openCodeAlive: { true })
        let chats = try await reader.read()
        precondition(chats.map(\.id) == ["active", "fresh-unmarked", "marker", "root", "died"])
        precondition(chats.allSatisfy { $0.harness == .openCode })
        precondition(chats[0].title == "Untitled chat" && chats[0].agents.first?.model == "plain-model")
        precondition(chats[2].title == "Foreground GLM run" && chats[2].agents.first?.status == .working)
        let agents = chats[3].agents
        precondition(agents.map(\.id) == ["root", "child", "grandchild"])
        precondition(agents.map(\.status) == [.idle, .working, .working])
        precondition(agents.map(\.depth) == [0, 1, 2])
        precondition(agents[0].model == "root-model")
        precondition(agents[0].usage == ["OpenCode Go", "Session total: 100 tokens"])
        precondition(agents[1].label == "Run checks" && agents[1].nickname == "general")
        precondition(agents[1].model == "child-model")
        precondition(agents[1].usage == ["Current turn: 31 tokens", "Session total: 158 tokens"])
        precondition(agents[2].label == "Sub-agent" && agents[2].model == "Unknown" && agents[2].usage.isEmpty)

        // A stale busy row without a suspension marker now expires with the shared freshness
        // cutoff, and the >10-minute killed run stays excluded while a process is still alive.
        precondition(!chats.contains { ["unmarked", "killed"].contains($0.id) })

        // Once no OpenCode process survives, every busy row is a leftover from an exited process:
        // the killed run disappears immediately instead of waiting for the freshness cutoff.
        let withoutProcess = try await OpenCodeReader(database: modern.url, openCodeAlive: { false }).read()
        precondition(withoutProcess.isEmpty)

        try modern.execute("UPDATE session_v2 SET time_idle = \(now) WHERE time_busy IS NOT NULL")
        let finished = try await reader.read()
        precondition(finished.isEmpty)

        let legacy = try Fixture(directory.appendingPathComponent("legacy.db"))
        let stale = now - 660_000
        try legacy.execute("""
            CREATE TABLE session (
              id TEXT PRIMARY KEY, parent_id TEXT, title TEXT, time_created INTEGER, time_updated INTEGER
            );
            CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
            INSERT INTO session VALUES
              ('live', NULL, 'Legacy active', \(now), \(now)),
              ('stale', NULL, 'Legacy stale', \(stale), \(now)),
              ('done', NULL, 'Legacy done', \(now), \(now));
            INSERT INTO message VALUES
              ('m1', 'live', \(now), \(now), '{"role":"user"}'),
              ('m2', 'live', \(now + 1), \(now + 1), '{"role":"assistant","modelID":"legacy-model","tokens":{"total":13}}'),
              ('m3', 'stale', \(stale), \(stale), '{"role":"assistant"}'),
              ('m4', 'done', \(now), \(now), '{"role":"assistant","time":{"completed":\(now)}}');
            """)
        let legacyChats = try await OpenCodeReader(database: legacy.url, openCodeAlive: { true }).read()
        precondition(legacyChats.map(\.id) == ["live"])
        precondition(legacyChats[0].agents.first?.model == "legacy-model")
        precondition(legacyChats[0].agents.first?.usage == ["Current turn: 13 tokens"])
        print("OpenCode fixtures passed")
    }

    private final class Fixture {
        let url: URL
        private var connection: OpaquePointer?

        init(_ url: URL) throws {
            self.url = url
            guard sqlite3_open(url.path, &connection) == SQLITE_OK else {
                sqlite3_close(connection)
                throw CocoaError(.fileWriteUnknown)
            }
        }

        deinit { sqlite3_close(connection) }

        func execute(_ sql: String) throws {
            guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "OpenCode fixture", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(connection))
                ])
            }
        }
    }
}
