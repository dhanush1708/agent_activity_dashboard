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
              ('killed', NULL, 'Killed run', NULL, NULL,
               \(now - 661_000), \(now - 660_000), \(now - 660_000), NULL, NULL, \(now - 660_000) + 1, 0, 0, 0, 0, 0);
            INSERT INTO session_message VALUES
              ('m1', 'child', 'assistant', 1, \(childBusy - 1_000), \(childBusy - 1_000), '{"tokens":{"input":100}}'),
              ('m2', 'child', 'assistant', 2, \(childBusy), \(childBusy), '{"tokens":{"input":7,"output":3,"reasoning":5,"cache":{"read":3,"write":2}}}'),
              ('m3', 'child', 'compaction', 3, \(childBusy + 10_000), \(childBusy + 10_000), '{"tokens":{"input":9,"output":2}}'),
              ('m4', 'child', 'user', 4, \(childBusy + 20_000), \(childBusy + 20_000), '{"tokens":{"input":500}}');
            """)
        let reader = OpenCodeReader(database: modern.url)
        let chats = try await reader.read()
        precondition(chats.map(\.id) == ["active", "marker", "root"])
        precondition(chats.allSatisfy { $0.harness == .openCode })
        precondition(chats[0].title == "Untitled chat" && chats[0].agents.first?.model == "plain-model")
        precondition(chats[1].title == "Foreground GLM run" && chats[1].agents.first?.status == .working)
        let agents = chats[2].agents
        precondition(agents.map(\.id) == ["root", "child", "grandchild"])
        precondition(agents.map(\.status) == [.idle, .working, .working])
        precondition(agents.map(\.depth) == [0, 1, 2])
        precondition(agents[0].model == "root-model")
        precondition(agents[0].usage == ["OpenCode Go", "Session total: 100 tokens"])
        precondition(agents[1].label == "Run checks" && agents[1].nickname == "general")
        precondition(agents[1].model == "child-model")
        precondition(agents[1].usage == ["Current turn: 31 tokens", "Session total: 158 tokens"])
        precondition(agents[2].label == "Sub-agent" && agents[2].model == "Unknown" && agents[2].usage.isEmpty)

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
        let legacyChats = try await OpenCodeReader(database: legacy.url).read()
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
