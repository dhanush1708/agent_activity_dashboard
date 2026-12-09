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

enum Harness: String, CaseIterable, Sendable {
    case codex = "Codex"
    case openCode = "OpenCode"
    case claude = "Claude Code"
    case antigravity = "Antigravity"
    case applyPilot = "ApplyPilot"
}

struct Chat: Identifiable, Sendable {
    let id: String
    let title: String
    let agents: [Agent]
    let harness: Harness

    init(id: String, title: String, agents: [Agent], harness: Harness = .codex) {
        self.id = id
        self.title = title
        self.agents = agents
        self.harness = harness
    }
}

struct Agent: Identifiable, Sendable {
    let id: String
    let label: String
    let nickname: String?
    let model: String
    let working: Bool
    let depth: Int
    let usage: [String]
}
