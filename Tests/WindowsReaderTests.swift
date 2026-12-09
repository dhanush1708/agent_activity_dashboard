import Foundation

@main
enum WindowsReaderTests {
    static func main() async throws {
        let populated = try WindowsReader.decode(Data(snapshot.utf8))
        precondition(abs(populated.updated.timeIntervalSince1970 - 1_796_786_861.346) < 0.002)
        precondition(populated.chats.map(\.id) == ["root", "batch", "windows/workerGroup/3"])

        let chat = populated.chats[0]
        precondition(chat.title == "Example chat")
        precondition(chat.agents.map(\.id) == ["root", "first", "nested", "second"])
        precondition(chat.agents.map(\.depth) == [0, 1, 2, 1])
        precondition(chat.agents.map(\.status) == [.waiting, .working, .waiting, .working])
        precondition(chat.agents.map(\.label) == ["Root agent", "Check source", "Compare logs", "Write notes"])
        precondition(chat.agents[1].nickname == "Ada")
        precondition(chat.agents[1].model == "gpt-6.2-sol")
        precondition(chat.agents[1].usage == ["\(1_234.formatted()) tokens this turn"])
        precondition(chat.agents[2].usage.isEmpty)
        precondition(chat.agents[3].usage.isEmpty)

        let batch = populated.chats[1]
        precondition(batch.harness == .applyPilot && chat.harness == .codex)
        precondition(batch.agents.map(\.label) == ["Batch total", "Fill forms", "Worker 2"])
        precondition(batch.agents[0].model.isEmpty)
        precondition(batch.agents[0].usage == ["850 tokens · 2 attempts with usage · 30 cached input tokens"])
        precondition(batch.agents[1].depth == 0 && batch.agents[1].nickname == "Worker 1")
        precondition(batch.agents[1].usage == ["700 tokens in last reported attempt"])
        precondition(batch.agents[2].status == .idle && batch.agents[2].usage == ["0 tokens in last reported attempt"])
        precondition(populated.chats[2].agents.count == 1)
        precondition(populated.chats[2].agents[0].usage == ["No usage reported yet"])

        let empty = try WindowsReader.decode(Data(#"{"updatedAt":"2026-12-09T03:27:41Z","chats":[]}"#.utf8))
        precondition(empty.chats.isEmpty)
        let invalid = try? WindowsReader.decode(Data(#"{"updatedAt":"invalid","chats":[]}"#.utf8))
        precondition(invalid == nil)
        print("Windows reader fixtures passed.")

        if CommandLine.arguments.contains("--live") {
            let live = try await WindowsReader.read()
            print("Windows endpoint returned \(live.chats.count) activity groups, updated \(live.updated).")
        }
    }

    private static let snapshot = """
    {
        "updatedAt": "2026-12-09T03:27:41.346864+00:00",
        "chats": [
            {
                "id": "root", "title": "Example chat", "status": "waiting", "model": "gpt-6.2-astra",
                "agents": [
                    {"id": "second", "taskName": "write_notes", "status": "working"},
                    {"id": "finished", "name": "Finished", "status": "done"},
                    {
                        "id": "first", "taskName": " check-source ", "name": "Ada", "status": "working",
                        "model": "gpt-6.2-sol", "tokens": 1234,
                        "agents": [{"id": "nested", "taskName": "compare_logs", "status": "waiting", "tokens": -1}]
                    }
                ]
            },
            {"id": "closed", "title": "Closed", "status": "done"},
            {
                "id": "batch", "title": "ApplyPilot", "kind": "workerGroup",
                "reportedUsage": {"tokens": 850, "attempts": 2, "cachedInput": 30},
                "agents": [
                    {
                        "id": "worker", "kind": "worker", "taskName": "fill_forms", "name": "Worker 1",
                        "status": "working", "model": "gpt-6.2-sol", "tokens": 9000, "lastReportedTokens": 700
                    },
                    {"id": "idle-worker", "kind": "worker", "name": "Worker 2", "status": "idle", "lastReportedTokens": 0}
                ]
            },
            {
                "title": "ApplyPilot", "kind": "workerGroup",
                "reportedUsage": {"tokens": 0, "attempts": 0}
            }
        ]
    }
    """
}
