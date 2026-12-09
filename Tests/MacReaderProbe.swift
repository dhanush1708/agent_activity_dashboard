import Foundation

@main
struct MacReaderProbe {
    static func main() async throws {
        let arguments = CommandLine.arguments.dropFirst()
        let checks = max(1, arguments.first.flatMap(Int.init) ?? 1)
        let reader = arguments.dropFirst().first.map {
            MacReader(home: URL(fileURLWithPath: $0, isDirectory: true))
        } ?? MacReader()
        for index in 0..<checks {
            if index > 0 {
                try await Task.sleep(for: .seconds(3))
            }
            let start = ContinuousClock.now
            let chats = try await reader.read()
            print("\(chats.count) active chats, read in \(start.duration(to: .now))")
            for chat in chats {
                print("\(chat.completedAgents.count) completed agents hidden")
                precondition(chat.agents.first?.depth == 0)
                for agent in chat.agents {
                    let indent = String(repeating: "  ", count: agent.depth)
                    let nickname = agent.nickname.map { " (\($0))" } ?? ""
                    let state = agent.status.rawValue
                    print("\(indent)\(agent.label)\(nickname) | \(agent.model) | \(state) | \(agent.usage.joined(separator: " | "))")
                }
            }
        }
    }
}
