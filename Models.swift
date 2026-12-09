import Foundation

struct ActivitySourceMissing: LocalizedError {
    let database: URL

    var errorDescription: String? { "Could not find \(database.lastPathComponent)." }

    static func check(_ database: URL) throws {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: database.path)
        } catch CocoaError.fileNoSuchFile {
            throw Self(database: database)
        } catch CocoaError.fileReadNoSuchFile {
            throw Self(database: database)
        } catch {
            // Leave the original database error in place when the file's status is unknown.
        }
    }
}

struct Harness: RawRepresentable, Hashable, Sendable {
    let rawValue: String
    static let codex = Harness(rawValue: "Codex")
    static let openCode = Harness(rawValue: "OpenCode")
    static let claude = Harness(rawValue: "Claude Code")
    static let antigravity = Harness(rawValue: "Antigravity")
    static let applyPilot = Harness(rawValue: "ApplyPilot")
    static let builtIn: [Harness] = [.codex, .openCode, .claude, .antigravity, .applyPilot]
}

struct Chat: Identifiable, Sendable {
    let id: String
    let title: String
    let agents: [Agent]
    let completedAgents: [Agent]
    let harness: Harness

    init(id: String, title: String, agents: [Agent], harness: Harness = .codex, completedAgents: [Agent] = []) {
        self.id = id
        self.title = title
        self.agents = agents
        self.completedAgents = completedAgents
        self.harness = harness
    }
}

struct Agent: Identifiable, Sendable {
    let id: String
    let label: String
    let nickname: String?
    let model: String
    enum Status: String, Sendable {
        case working = "Working", waiting = "Waiting", idle = "Idle", completed = "Completed"
    }
    let status: Status
    var working: Bool { status == .working }
    let depth: Int
    let usage: [String]
}
