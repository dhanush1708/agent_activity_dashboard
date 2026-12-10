import Foundation

@main
@MainActor
enum StaleProbe {
    static func main() async throws {
        let pi = Harness(rawValue: "Pi")
        let mixed = DeviceSnapshot(chats: [
            Chat(id: "first", title: "One", agents: [], harness: pi),
            Chat(id: "second", title: "Two", agents: [], harness: .codex),
            Chat(id: "third", title: "Three", agents: [], harness: pi),
            Chat(id: "fourth", title: "Four", agents: [], harness: .openCode)
        ])
        precondition(mixed.harnessGroups.map(\.id) == [.codex, .openCode, pi])
        precondition(mixed.harnessGroups.map { $0.chats.map(\.id) } == [["second"], ["fourth"], ["first", "third"]])
        precondition(DeviceSnapshot().harnessGroups.isEmpty)
        print("Harness groups preserve chat order, include custom sources and omit empty groups.")
        let suite = "agent-activity-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ActivityStore(defaults: defaults)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let sample = #"{"updatedAt":"2026-12-09T00:00:00Z","chats":[{"id":"1","title":"Build","model":"demo","status":"working","tokens":150}]}"#
        try Data(sample.utf8).write(to: file)
        var local = CustomSource(harness: "Example", location: file.path)
        try store.save(local)
        let remote = CustomSource(device: "Studio", harness: "Example", kind: .https, location: "https://example.test/activity")
        try store.save(remote)
        let restored = ActivityStore(defaults: defaults)
        precondition(restored.sources == [local, remote] && restored.devices.last?.rawValue == "Studio")
        precondition(restored.harnesses.filter { $0.rawValue == "Example" }.count == 1)
        precondition((try? restored.save(CustomSource(harness: "Example", location: "/tmp/another.json"))) == nil)
        store.selectedDevice = Device(rawValue: "Studio")
        store.remove(remote)
        precondition(store.selectedDevice == nil)
        store.harness = Harness(rawValue: "Example")
        store.setVisible(true)
        defer { store.setVisible(false) }

        try await waitFor("local custom source") {
            store.snapshot(.mac).chats.first?.title == "Build"
        }
        let old = local
        local.harness = "Renamed"
        try store.save(local)
        precondition(store.harness == nil && store.snapshots[.custom(old)] == nil)
        store.harness = Harness(rawValue: "Renamed")
        try await waitFor("renamed source") { store.snapshot(.mac).chats.first?.harness == store.harness }
        store.remove(local)
        precondition(store.harness == nil && store.snapshots[.custom(local)] == nil)
        precondition(ActivityStore(defaults: defaults).sources.isEmpty)
        print("Custom sources passed persistence, duplicate, filter, edit and removal checks.")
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
        precondition(initialUpdate == MockWindowsReader.updated)

        store.reload()
        try await waitFor("manual reload with Windows failure and fresh Mac snapshot", timeout: .seconds(1)) {
            guard let windows = store.snapshots[.windows], case .unavailable(let reason) = windows.state,
                  let mac = store.snapshots[.mac], case .connected = mac.state else { return false }
            return reason == "Fixture Windows outage" && mac.chats.first?.id == "mac-2"
        }
        precondition(store.snapshots[.windows]?.updated == initialUpdate)
        precondition(store.snapshots[.windows]?.chats.map(\.id) == ["windows-first"])
        print("Windows outage retained its last snapshot while Mac refreshed successfully.")

        try await waitFor("slow Windows read to start") { MockWindowsReader.calls == 3 }
        store.reload()
        try await Task.sleep(for: .milliseconds(100))
        precondition(MockWindowsReader.calls == 3)
        store.setVisible(false)
        try await waitFor("slow Windows read to cancel") { MockWindowsReader.slowReadCancelled }
        precondition(WindowsSSH.attempts == 1)
        precondition(store.snapshots[.windows]?.updated == initialUpdate)
        store.reload()
        try await Task.sleep(for: .milliseconds(100))
        precondition(MockWindowsReader.calls == 3)
        print("Reload starts immediately, skips in-flight reads and does nothing while hidden.")
        let recovered = ActivityStore(defaults: defaults)
        recovered.setVisible(true)
        defer { recovered.setVisible(false) }
        try await waitFor("initial recovery and immediate retry") {
            recovered.snapshots[.windows]?.chats.first?.id == "recovered"
        }
        precondition(WindowsSSH.attempts == 2 && MockWindowsReader.calls == 5)
        precondition(!recovered.recovering)
        print("An unavailable dashboard triggered recovery and an immediate successful retry.")
    }

    private static func waitFor(_ milestone: String, timeout: Duration = .seconds(6), _ test: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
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
enum MockWindowsReader {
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
