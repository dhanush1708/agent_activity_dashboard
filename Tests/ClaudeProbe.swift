import Darwin
import Foundation

@main
enum ClaudeProbe {
    static func main() async throws {
        let local = try await ClaudeReader().read()
        print("\(local.count) active local Claude Code chats")

        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let registry = home.appendingPathComponent("sessions")
        let project = home.appendingPathComponent("projects/-tmp-claude-fixture")
        let sessionId = UUID().uuidString
        let root = project.appendingPathComponent(sessionId + ".jsonl")
        let agents = project.appendingPathComponent(sessionId).appendingPathComponent("subagents")
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)

        let pid = getpid()
        let now = Date()
        let session = registry.appendingPathComponent("\(pid).json")
        func register(_ date: Date) throws {
            try JSONSerialization.data(withJSONObject: [
                "pid": pid, "sessionId": sessionId, "cwd": "/tmp/claude fixture",
                "startedAt": date.timeIntervalSince1970 * 1_000, "name": "Test session"
            ]).write(to: session)
        }
        try register(now)
        let timestamp = now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        try append(root, ["type": "user", "timestamp": timestamp, "message": ["content": "Fixture prompt"]])
        let reader = ClaudeReader(home: home)

        let running = try await reader.read()
        precondition(running.count == 1 && running[0].id == sessionId && running[0].harness == .claude)
        precondition(running[0].agents[0].working && running[0].title == "Test session")

        let sharedUsage = ["input_tokens": 10, "output_tokens": 5, "cache_read_input_tokens": 7]
        try append(root, assistant("root-message", model: "claude-sonnet-4-6", stop: "tool_use", usage: sharedUsage,
                                   content: [["type": "text", "text": "Starting an agent"]]))
        try append(root, assistant("root-message", model: "claude-sonnet-4-6", stop: "tool_use", usage: sharedUsage,
                                   content: [["type": "tool_use", "name": "Agent", "id": "tool-1",
                                              "input": ["description": "Check fixture"]]]))
        try append(root, ["type": "progress", "parentToolUseID": "tool-1",
                          "data": ["type": "agent_progress", "agentId": "fixture"]])
        let agent = agents.appendingPathComponent("agent-fixture.jsonl")
        try append(agent, ["type": "user", "isSidechain": true, "timestamp": timestamp,
                           "message": ["content": "Run the fixture"]])
        try append(agent, assistant("agent-message", model: "claude-haiku-4-5", stop: "tool_use", usage: sharedUsage))
        let active = try await reader.read()
        precondition(active.first?.agents.map(\.depth) == [0, 1])
        precondition(active.first?.agents.map(\.model) == ["claude-sonnet-4-6", "claude-haiku-4-5"])
        precondition(active.first?.agents[0].usage == ["Current turn: 22 tokens"])
        precondition(active.first?.agents[1].working == true)

        try append(root, ["type": "user", "toolUseResult": ["agentId": "fixture", "status": "async_launched"],
                         "message": ["content": [["type": "tool_result", "tool_use_id": "tool-1"]]]])
        try append(root, assistant("root-done", model: "claude-sonnet-4-6", stop: "end_turn", usage: [:]))
        let background = try await reader.read()
        precondition(background.first?.agents.map(\.status) == [.idle, .working])

        let finished = try JSONSerialization.data(withJSONObject:
            assistant("agent-done", model: "claude-haiku-4-5", stop: "end_turn", usage: [:]))
        try write(agent, data: finished.dropLast())
        let partial = try await reader.read()
        precondition(partial.first?.agents.last?.working == true)
        try write(agent, data: finished.suffix(1) + Data([10]))
        let idle = try await reader.read()
        precondition(idle.isEmpty)

        try append(root, ["type": "user", "timestamp": timestamp, "message": ["content": "One more turn"]])
        try append(root, assistant("question", model: "claude-sonnet-4-6", stop: "tool_use", usage: [:],
                                   content: [["type": "tool_use", "name": "AskUserQuestion", "id": "question-1"]]))
        let waiting = try await reader.read()
        precondition(waiting.first?.agents.map(\.status) == [.waiting])
        try register(now.addingTimeInterval(-60))
        let stale = try await reader.read()
        precondition(stale.isEmpty)
        print("Claude fixture confirmed active turns, background agents, question waits, token deduplication and stale PID rejection.")
    }

    private static func assistant(_ id: String, model: String, stop: String, usage: [String: Int],
                                  content: [[String: Any]] = []) -> [String: Any] {
        ["type": "assistant", "message": ["id": id, "model": model, "stop_reason": stop,
                                         "usage": usage, "content": content]]
    }

    private static func append(_ url: URL, _ object: [String: Any]) throws {
        try write(url, data: JSONSerialization.data(withJSONObject: object) + Data([10]))
    }

    private static func write(_ url: URL, data: Data) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return try data.write(to: url) }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: data)
    }
}
