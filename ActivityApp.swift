import AppKit
import SwiftUI

enum Device: String, CaseIterable, Identifiable {
    case mac = "Mac"
    case windows = "Windows"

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
}

enum Feed: String, CaseIterable {
    case mac, windows, openCode, claude, antigravity, remote, remoteAntigravity
    var device: Device {
        self == .windows || self == .remote || self == .remoteAntigravity ? .windows : .mac
    }
    var harnesses: [Harness] {
        switch self {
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
    @Published var scope = ActivityView.Scope.all
    @Published var harness: Harness?
    @Published private(set) var recovering = false

    private let macReader = MacReader()
    private let openCodeReader = OpenCodeReader()
    private let claudeReader = ClaudeReader()
    private let antigravityReader = AntigravityReader()
    private var polls: [Feed: Task<Void, Never>] = [:]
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
        if device == .windows && !windowsEnabled { return [] }
        return Feed.allCases.filter { feed in
            feed.device == device && (harness.map { feed.harnesses.contains($0) } ?? true)
        }
    }

    func snapshot(_ device: Device) -> DeviceSnapshot {
        if device == .windows && !windowsEnabled { return DeviceSnapshot(state: .notConfigured) }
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
            for source in Feed.allCases where source != .remoteAntigravity && (source.device == .mac || windowsEnabled) {
                polls[source] = Task { [weak self] in
                    let clock = ContinuousClock()
                    var deadline = clock.now
                    while !Task.isCancelled {
                        await self?.refresh(source)
                        repeat { deadline += .seconds(3) } while deadline < clock.now
                        do { try await clock.sleep(until: deadline) } catch { break }
                    }
                }
            }
        } else if !visible && !polls.isEmpty {
            for task in polls.values { task.cancel() }
            polls.removeAll()
            if windowsEnabled { WindowsSSH.stopReading() }
            recovering = false
            trace("polling suspended")
        }
    }

    private func refresh(_ source: Feed) async {
        trace("read \(source.rawValue)")
        do {
            let result: (chats: [Chat], updated: Date)
            switch source {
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
                        trace("received \(feed.rawValue): \(chats.count) chats")
                    } catch {
                        snapshots[feed, default: DeviceSnapshot()].state = .unavailable(error.localizedDescription)
                        trace("failed \(feed.rawValue): \(error.localizedDescription)")
                    }
                }
                return
            case .windows:
                do {
                    result = try await WindowsReader.read()
                } catch {
                    try Task.checkCancellation()
                    guard windowsRecoveryEnabled, WindowsReader.shouldRecover(error),
                          ContinuousClock.now >= nextRecovery else { throw error }
                    nextRecovery = ContinuousClock.now.advanced(by: .seconds(60))
                    snapshots[.windows, default: DeviceSnapshot()].state = .unavailable(error.localizedDescription)
                    recovering = true
                    defer { if !Task.isCancelled { recovering = false } }
                    trace("checking dashboard over SSH")
                    try await WindowsSSH.recover()
                    try Task.checkCancellation()
                    result = try await WindowsReader.read()
                }
            }
            try Task.checkCancellation()
            if source == .windows { nextRecovery = .now }
            snapshots[source] = DeviceSnapshot(state: .connected, chats: result.chats, updated: result.updated)
            trace("received \(source.rawValue): \(result.chats.count) chats")
        } catch {
            if Task.isCancelled { return }
            let state: DeviceSnapshot.State = error is ActivitySourceMissing && snapshots[source]?.updated == nil
                ? .notDetected
                : .unavailable(error.localizedDescription)
            snapshots[source, default: DeviceSnapshot()].state = state
            if source == .remote {
                snapshots[.remoteAntigravity, default: DeviceSnapshot()].state = .unavailable(error.localizedDescription)
            }
            trace("failed \(source.rawValue): \(error.localizedDescription)")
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

    private func installMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let windowItem = NSMenuItem()
        menu.addItem(appItem)
        menu.addItem(windowItem)

        let appMenu = NSMenu(title: Self.name)
        appItem.submenu = appMenu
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
