import Foundation

@main
@MainActor
enum StaleProbe {
    static func main() async throws {
        let store = ActivityStore()
        store.setVisible(true)
        defer { store.setVisible(false) }

        try await waitFor("initial Windows and Mac snapshots") {
            guard let windows = store.snapshots[.windows], case .connected = windows.state,
                  let mac = store.snapshots[.mac], case .connected = mac.state else { return false }
            return windows.chats.first?.id == "windows-first" && mac.chats.first?.id == "mac-1"
        }
        try await waitFor("SSH snapshot") { store.snapshots[.remote]?.updated != nil }
        precondition(store.snapshot(.windows).chats.count == 2)
        store.harness = .openCode
        precondition(store.snapshot(.windows).chats.map(\.id) == ["remote"])
        precondition(store.snapshot(.mac).chats.isEmpty)
        store.harness = .claude
        precondition(store.feeds(.windows).isEmpty)
        store.harness = nil
        let initialUpdate = store.snapshots[.windows]?.updated
        precondition(initialUpdate == WindowsReader.updated)

        try await waitFor("Windows failure and fresh Mac snapshot") {
            guard let windows = store.snapshots[.windows], case .unavailable(let reason) = windows.state,
                  let mac = store.snapshots[.mac], case .connected = mac.state else { return false }
            return reason == "Fixture Windows outage" && mac.chats.first?.id == "mac-2"
        }
        precondition(store.snapshots[.windows]?.updated == initialUpdate)
        precondition(store.snapshots[.windows]?.chats.map(\.id) == ["windows-first"])
        print("Windows outage retained its last snapshot while Mac refreshed successfully.")

        try await waitFor("slow Windows read to start") { WindowsReader.calls == 3 }
        store.setVisible(false)
        try await waitFor("slow Windows read to cancel") { WindowsReader.slowReadCancelled }
        precondition(WindowsSSH.attempts == 1)
        precondition(store.snapshots[.windows]?.updated == initialUpdate)
        print("Suspending polling cancelled the in-flight Windows read.")
        let recovered = ActivityStore()
        recovered.setVisible(true)
        defer { recovered.setVisible(false) }
        try await waitFor("initial recovery and immediate retry") {
            recovered.snapshots[.windows]?.chats.first?.id == "recovered"
        }
        precondition(WindowsSSH.attempts == 2 && WindowsReader.calls == 5)
        precondition(!recovered.recovering)
        print("An unavailable dashboard triggered recovery and an immediate successful retry.")
    }

    private static func waitFor(_ milestone: String, _ test: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !test() {
            guard ContinuousClock.now < deadline else { throw ProbeError.timeout(milestone) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private enum ProbeError: Error {
        case timeout(String)
    }
}

private enum FixtureError: LocalizedError {
    case disconnected

    var errorDescription: String? { "Fixture Windows outage" }
}

@MainActor
enum WindowsReader {
    static func shouldRecover(_ error: Error) -> Bool { true }
    static let updated = Date(timeIntervalSince1970: 1_796_786_861)
    private(set) static var calls = 0
    private(set) static var slowReadCancelled = false

    static func read() async throws -> (chats: [Chat], updated: Date) {
        calls += 1
        switch calls {
        case 1:
            return ([Chat(id: "windows-first", title: "Windows fixture", agents: [])], updated)
        case 5:
            return ([Chat(id: "recovered", title: "Retry", agents: [])], Date())
        case 2, 4:
            throw FixtureError.disconnected
        default:
            do {
                try await Task.sleep(for: .seconds(30))
            } catch is CancellationError {
                slowReadCancelled = true
                throw CancellationError()
            }
            throw FixtureError.disconnected
        }
    }
}

actor MacReader {
    private var calls = 0

    func read() async throws -> [Chat] {
        calls += 1
        return [Chat(id: "mac-\(calls)", title: "Mac fixture", agents: [])]
    }
}

@MainActor
enum WindowsSSH {
    static func stopReading() {}
    static var attempts = 0
    static func recover() async throws {
        attempts += 1
        if attempts == 1 { throw FixtureError.disconnected }
    }
    static func readFeeds() async throws -> [Harness: Result<[Chat], Error>] {
        [.openCode: .success([Chat(id: "remote", title: "OC", agents: [], harness: .openCode)]),
         .antigravity: .success([])]
    }
}

actor EmptyReader {
    func read() throws -> [Chat] { [] }
}
typealias OpenCodeReader = EmptyReader
typealias ClaudeReader = EmptyReader
typealias AntigravityReader = EmptyReader
