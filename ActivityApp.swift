import AppKit
import SwiftUI

struct Device: RawRepresentable, Identifiable, Hashable, Sendable {
    let rawValue: String
    static let mac = Device(rawValue: "Mac")
    static let windows = Device(rawValue: "Windows")

    var id: String { rawValue }
    var symbol: String { self == .mac ? "laptopcomputer" : "desktopcomputer" }
}

struct DeviceSnapshot {
    enum State {
        case checking
        case connected
        case notConfigured
        case notDetected
        case unavailable(String)
    }

    var state = State.checking
    var chats: [Chat] = []
    var updated: Date?

    struct Group: Identifiable {
        let id: Harness
        let chats: [Chat]
    }

    var harnessGroups: [Group] {
        let groups = Dictionary(grouping: chats, by: \.harness)
        return groups.map { Group(id: $0.key, chats: $0.value) }
            .sorted { $0.id.rawValue.localizedStandardCompare($1.id.rawValue) == .orderedAscending }
    }
}

enum Feed: Hashable {
    case mac, windows, openCode, claude, antigravity, remote, remoteAntigravity
    case custom(CustomSource)

    static let builtIn: [Feed] = [.mac, .windows, .openCode, .claude, .antigravity, .remote, .remoteAntigravity]

    var traceName: String {
        if case .custom = self { return "custom" }
        return String(describing: self)
    }
    var device: Device {
        if case .custom(let source) = self { return Device(rawValue: source.device) }
        return self == .windows || self == .remote || self == .remoteAntigravity ? .windows : .mac
    }
    var harnesses: [Harness] {
        switch self {
        case .custom(let source): [Harness(rawValue: source.harness)]
        case .mac: [.codex]
        case .windows: [.codex, .applyPilot]
        case .openCode: [.openCode]
        case .claude: [.claude]
        case .antigravity: [.antigravity]
        case .remote: [.openCode]
        case .remoteAntigravity: [.antigravity]
        }
    }
}

@MainActor
final class ActivityStore: ObservableObject {
    @Published private(set) var snapshots: [Feed: DeviceSnapshot] = [:]
    @Published var selectedDevice: Device?
    @Published private(set) var sources: [CustomSource] = []
    var showSettings: (SettingsPage) -> Void = { _ in }
    private let defaults: UserDefaults
    private let settingsKey = "activitySources.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: settingsKey),
           let saved = try? JSONDecoder().decode([CustomSource].self, from: data) {
            for source in saved where !sources.contains(where: { $0.id == source.id }) {
                if (try? validate(source)) != nil { sources.append(source) }
            }
        }
    }

    var devices: [Device] {
        var result: [Device] = [.mac, .windows]
        for source in sources {
            let device = Device(rawValue: source.device)
            if !result.contains(device) { result.append(device) }
        }
        return result
    }

    var visibleDevices: [Device] { selectedDevice.map { [$0] } ?? devices }

    var harnesses: [Harness] {
        var result = Harness.builtIn
        for source in sources {
            let name = Harness(rawValue: source.harness)
            if !result.contains(name) { result.append(name) }
        }
        return result
    }

    private var activeFeeds: [Feed] {
        Feed.builtIn.filter { $0.device == .mac || windowsEnabled } + sources.map(Feed.custom)
    }

    func validate(_ source: CustomSource) throws {
        func reject(_ message: String) -> NSError {
            NSError(domain: "ActivitySources", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        for (name, reserved) in [(source.device, "All devices"), (source.harness, "All harnesses")] {
            guard (1...48).contains(name.count), name == name.trimmingCharacters(in: .whitespacesAndNewlines),
                  name.rangeOfCharacter(from: .controlCharacters) == nil,
                  name.caseInsensitiveCompare(reserved) != .orderedSame else {
                throw reject("Use a name of 1 to 48 characters without leading or trailing spaces.")
            }
        }
        let other = sources.filter { $0.id != source.id }
        for (name, names) in [(source.device, ["Mac", "Windows"] + other.map(\.device)),
                              (source.harness, Harness.builtIn.map(\.rawValue) + other.map(\.harness))] {
            if let canonical = names.first(where: { $0 != name && $0.caseInsensitiveCompare(name) == .orderedSame }) {
                throw reject("Use the existing spelling “\(canonical)” to keep results together.")
            }
        }
        guard source.kind == .https || source.device == "Mac" else {
            throw reject("Choose an HTTPS feed for a remote device.")
        }
        guard !Feed.builtIn.contains(where: { feed in
            (feed.device == .mac || windowsEnabled) && feed.device.rawValue == source.device &&
            feed.harnesses.contains(Harness(rawValue: source.harness))
        }), !other.contains(where: { $0.device == source.device && $0.harness == source.harness }) else {
            throw reject("This device already has that harness. Edit the existing source or choose another name.")
        }
        guard !other.contains(where: { $0.kind == source.kind && (source.kind == .pi || $0.location == source.location) }) else {
            throw reject("This source is already connected.")
        }
        try CustomReader.validate(source)
    }

    func save(_ source: CustomSource) throws {
        try validate(source)
        var next = sources
        if let index = next.firstIndex(where: { $0.id == source.id }) { next[index] = source }
        else { next.append(source) }
        replaceSources(next)
    }

    func remove(_ source: CustomSource) {
        replaceSources(sources.filter { $0.id != source.id })
    }

    private func replaceSources(_ next: [CustomSource]) {
        guard let encoded = try? JSONEncoder().encode(next) else { return }
        defaults.set(encoded, forKey: settingsKey)
        let visible = !polls.isEmpty
        for old in sources where !next.contains(old) {
            let feed = Feed.custom(old)
            polls.removeValue(forKey: feed)?.cancel()
            readingFeeds.remove(feed)
            snapshots.removeValue(forKey: feed)
        }
        sources = next
        if let selectedDevice, !devices.contains(selectedDevice) { self.selectedDevice = nil }
        if let harness, !harnesses.contains(harness) { self.harness = nil }
        if visible { startPolling() }
    }
    @Published var harness: Harness?
    @Published private(set) var recovering = false

    private let macReader = MacReader()
    private let openCodeReader = OpenCodeReader()
    private let claudeReader = ClaudeReader()
    private let antigravityReader = AntigravityReader()
    private var polls: [Feed: Task<Void, Never>] = [:]
    private var readingFeeds = Set<Feed>()
    private var nextRecovery = ContinuousClock.now

    private var windowsEnabled: Bool {
#if AGENT_ACTIVITY_TEST_BUILD
        true
#else
        WindowsConfiguration.current != nil
#endif
    }

    private var windowsRecoveryEnabled: Bool {
#if AGENT_ACTIVITY_TEST_BUILD
        true
#else
        WindowsConfiguration.current?.user != nil && WindowsConfiguration.current?.dashboardPath != nil
#endif
    }

    func feeds(_ device: Device) -> [Feed] {
        return activeFeeds.filter { feed in
            feed.device == device && (harness.map { feed.harnesses.contains($0) } ?? true)
        }
    }

    func snapshot(_ device: Device) -> DeviceSnapshot {
        if device == .windows && !windowsEnabled && feeds(device).isEmpty { return DeviceSnapshot(state: .notConfigured) }
        let sources = feeds(device)
        var result = DeviceSnapshot()
        var failures: [String] = []
        var checking = false
        var connected = false
        for source in sources {
            let part = snapshots[source] ?? DeviceSnapshot()
            result.chats += part.chats.filter { harness == nil || $0.harness == harness }
            if let date = part.updated { result.updated = max(result.updated ?? date, date) }
            switch part.state {
            case .checking: checking = true
            case .connected: connected = true
            case .notConfigured, .notDetected: break
            case .unavailable(let reason):
                let names = source.harnesses.filter { harness == nil || $0 == harness }.map(\.rawValue)
                failures.append(names.joined(separator: ", ") + " — " + reason)
            }
        }
        if !failures.isEmpty {
            result.state = .unavailable(failures.joined(separator: "\n"))
        } else if !checking {
            result.state = connected ? .connected : .notDetected
        }
        return result
    }

    func setVisible(_ visible: Bool) {
        if visible && polls.isEmpty {
            trace("polling resumed")
            startPolling()
        } else if !visible && !polls.isEmpty {
            for task in polls.values { task.cancel() }
            polls.removeAll()
            readingFeeds.removeAll()
            if windowsEnabled { WindowsSSH.stopReading() }
            recovering = false
            trace("polling suspended")
        }
    }

    func reload() {
        guard !polls.isEmpty else { return }
        trace("manual reload")
        for source in Array(polls.keys) where !readingFeeds.contains(source) {
            polls.removeValue(forKey: source)?.cancel()
        }
        startPolling()
    }

    private func startPolling() {
        for source in activeFeeds where source != .remoteAntigravity && polls[source] == nil {
            polls[source] = Task { [weak self] in
                let clock = ContinuousClock()
                var deadline = clock.now
                while !Task.isCancelled {
                    await self?.poll(source)
                    repeat { deadline += .seconds(3) } while deadline < clock.now
                    do { try await clock.sleep(until: deadline) } catch { break }
                }
            }
        }
    }

    private func poll(_ source: Feed) async {
        guard !Task.isCancelled else { return }
        readingFeeds.insert(source)
        await refresh(source)
        // A cancelled poll may have been replaced by a new one for this feed.
        if !Task.isCancelled { readingFeeds.remove(source) }
    }

#if AGENT_ACTIVITY_TEST_BUILD
    private typealias DashboardReader = MockWindowsReader
#else
    private typealias DashboardReader = WindowsReader
#endif

    private func refresh(_ source: Feed) async {
        trace("read \(source.traceName)")
        do {
            let result: (chats: [Chat], updated: Date)
            switch source {
            case .custom(let custom): result = try await CustomReader.snapshot(custom)
            case .mac: result = (try await macReader.read(), Date())
            case .openCode: result = (try await openCodeReader.read(), Date())
            case .claude: result = (try await claudeReader.read(), Date())
            case .antigravity: result = (try await antigravityReader.read(), Date())
            case .remote, .remoteAntigravity:
                let remote = try await WindowsSSH.readFeeds()
                try Task.checkCancellation()
                for (feed, kind) in [(Feed.remote, Harness.openCode), (.remoteAntigravity, .antigravity)] {
                    do {
                        guard let outcome = remote[kind] else { throw URLError(.cannotParseResponse) }
                        let chats = try outcome.get()
                        snapshots[feed] = DeviceSnapshot(state: .connected, chats: chats, updated: Date())
                        trace("received \(feed.traceName): \(chats.count) chats")
                    } catch {
                        snapshots[feed, default: DeviceSnapshot()].state = .unavailable(error.localizedDescription)
                        trace("failed \(feed.traceName): \(error.localizedDescription)")
                    }
                }
                return
            case .windows:
                do {
                    result = try await DashboardReader.read()
                } catch {
                    try Task.checkCancellation()
                    guard windowsRecoveryEnabled, DashboardReader.shouldRecover(error),
                          ContinuousClock.now >= nextRecovery else { throw error }
                    nextRecovery = ContinuousClock.now.advanced(by: .seconds(60))
                    snapshots[.windows, default: DeviceSnapshot()].state = .unavailable(error.localizedDescription)
                    recovering = true
                    defer { if !Task.isCancelled { recovering = false } }
                    trace("checking dashboard over SSH")
                    try await WindowsSSH.recover()
                    try Task.checkCancellation()
                    result = try await DashboardReader.read()
                }
            }
            try Task.checkCancellation()
            if source == .windows { nextRecovery = .now }
            snapshots[source] = DeviceSnapshot(state: .connected, chats: result.chats, updated: result.updated)
            trace("received \(source.traceName): \(result.chats.count) chats")
        } catch {
            if Task.isCancelled { return }
            let state: DeviceSnapshot.State = error is ActivitySourceMissing && snapshots[source]?.updated == nil
                ? .notDetected
                : .unavailable(error.localizedDescription)
            snapshots[source, default: DeviceSnapshot()].state = state
            if source == .remote {
                snapshots[.remoteAntigravity, default: DeviceSnapshot()].state = .unavailable(error.localizedDescription)
            }
            trace("failed \(source.traceName): \(error.localizedDescription)")
        }
    }
}

private let diagnostics = ProcessInfo.processInfo.environment["AGENT_ACTIVITY_TRACE"] == "1"

private func trace(_ message: @autoclosure () -> String) {
    guard diagnostics else { return }
    let timestamp = Date().formatted(.iso8601.time(includingFractionalSeconds: true))
    FileHandle.standardError.write(Data("\(timestamp) \(message())\n".utf8))
}

#if !AGENT_ACTIVITY_TEST_BUILD
@main
#endif
@MainActor
final class ActivityApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static let name = "Agent Activity Dashboard"
    private let store = ActivityStore()
    private var window: NSWindow?
    private var settingsWindow: NSWindow?
    private var isClosing = false
    private var isMinimizing = false
    private var isHiding = false

    static func main() {
        let app = NSApplication.shared
        let delegate = ActivityApp()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        store.showSettings = { [weak self] page in self?.openSettings(page) }
        installMenu()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = Self.name
        window.titlebarAppearsTransparent = true
        window.contentViewController = NSHostingController(rootView: ActivityView(store: store))
        window.contentMinSize = NSSize(width: 580, height: 430)
        window.setContentSize(NSSize(width: 780, height: 680))
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        updateVisibility()

        if ProcessInfo.processInfo.environment["AGENT_ACTIVITY_TEST"] == "1" {
            Task { await testLifecycle(window) }
        }
    }

    func applicationWillHide(_ notification: Notification) {
        trace("native applicationWillHide")
        isHiding = true
        updateVisibility()
    }

    func applicationDidHide(_ notification: Notification) {
        trace("native applicationDidHide")
    }

    func applicationWillUnhide(_ notification: Notification) {
        trace("native applicationWillUnhide")
    }

    func applicationDidUnhide(_ notification: Notification) {
        trace("native applicationDidUnhide")
        isHiding = false
        updateVisibility()
    }

    func windowWillMiniaturize(_ notification: Notification) {
        isMinimizing = true
        updateVisibility()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        isMinimizing = false
        updateVisibility()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if let window {
            trace("native occlusion changed: exposed=\(window.occlusionState.contains(.visible)), visible=\(window.isVisible), hidden=\(NSApp.isHidden)")
        }
        updateVisibility()
    }

    func windowWillClose(_ notification: Notification) {
        trace("native windowWillClose")
        settingsWindow?.close()
        isClosing = true
        updateVisibility()
    }

    func applicationWillTerminate(_ notification: Notification) {
        store.setVisible(false)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        trace("native applicationShouldHandleReopen")
        if let window, window.isMiniaturized {
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
        }
        return true
    }

    private func updateVisibility() {
        guard let window else { return }
        store.setVisible(
            !isClosing && !isMinimizing && !isHiding && !NSApp.isHidden &&
            window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        )
    }

    @objc private func reloadAction() { store.reload() }

    @objc private func settingsAction() { openSettings(.overview) }

    private func openSettings(_ page: SettingsPage) {
        let panel = settingsWindow ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 550),
                                               styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Settings"
        panel.isReleasedWhenClosed = false
        panel.contentViewController = NSHostingController(rootView: SettingsView(store: store, initial: page))
        if settingsWindow == nil { panel.center() }
        settingsWindow = panel
        panel.makeKeyAndOrderFront(nil)
    }

    private func installMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let windowItem = NSMenuItem()
        menu.addItem(appItem)
        let editItem = NSMenuItem()
        menu.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        editItem.submenu = edit
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let viewItem = NSMenuItem()
        menu.addItem(viewItem)
        let view = NSMenu(title: "View")
        viewItem.submenu = view
        view.addItem(withTitle: "Reload", action: #selector(reloadAction), keyEquivalent: "r").target = self
        menu.addItem(windowItem)

        let appMenu = NSMenu(title: Self.name)
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "Settings…", action: #selector(settingsAction), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide \(Self.name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(Self.name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let windowMenu = NSMenu(title: "Window")
        windowItem.submenu = windowMenu
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.mainMenu = menu
        NSApp.windowsMenu = windowMenu
    }

    private func testLifecycle(_ window: NSWindow) async {
        do {
            trace("test visible")
            try await Task.sleep(for: .seconds(4))
            trace("test minimize")
            window.miniaturize(nil)
            try await Task.sleep(for: .seconds(4))
            trace("test restore")
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .seconds(4))
            trace("test hide")
            NSApp.hide(nil)
            try await Task.sleep(for: .seconds(4))
            trace("test unhide")
            NSApp.unhide(nil)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .seconds(4))
            trace("test close")
            window.performClose(nil)
        } catch {
            trace("test cancelled")
        }
    }
}
