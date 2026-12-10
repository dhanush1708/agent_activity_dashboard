import SwiftUI

struct ActivityView: View {
    @ObservedObject var store: ActivityStore

    private func addButton(_ page: SettingsPage, _ title: String) -> some View {
        Button { store.showSettings(page) } label: {
            Image(systemName: "plus.circle").font(.system(size: 16, weight: .medium))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.indigo)
        .accessibilityLabel(title)
        .help(title)
    }

    private var devicePicker: some View {
        Picker("Devices", selection: $store.selectedDevice) {
            Text("All devices").tag(nil as Device?)
            ForEach(store.devices) { device in
                Text(device.rawValue).tag(Optional(device))
            }
        }.labelsHidden()
    }

    private var harnessPicker: some View {
        Picker("Harnesses", selection: $store.harness) {
            Text("All harnesses").tag(nil as Harness?)
            ForEach(store.harnesses, id: \.self) { harness in
                Text(harness.rawValue).tag(Optional(harness))
            }
        }.labelsHidden()
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 15) {
                HStack(spacing: 10) {
                    Image(systemName: "waveform.path")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 33, height: 33)
                        .background(.indigo.gradient, in: .rect(cornerRadius: 9))
                        .accessibilityHidden(true)
                    Text("Activity")
                        .font(.system(size: 25, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    ViewThatFits(in: .horizontal) {
                        devicePicker.pickerStyle(.segmented).fixedSize()
                        devicePicker.pickerStyle(.menu).frame(maxWidth: 215)
                    }
                    .id(store.devices)
                    addButton(.device, "Add device")
                    Divider().frame(height: 18)
                    Button { store.reload() } label: {
                        Label("Reload", systemImage: "arrow.clockwise")
                    }
                    .help("Refresh activity now (⌘R)")
                    Button { store.showSettings(.overview) } label: {
                        Image(systemName: "gearshape").font(.system(size: 16))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Settings")
                    .help("Settings (⌘,)")
                }

                HStack(spacing: 9) {
                    ViewThatFits(in: .horizontal) {
                        harnessPicker.pickerStyle(.segmented).fixedSize()
                        harnessPicker.pickerStyle(.menu).frame(maxWidth: 300)
                    }
                    .id(store.harnesses)
                    addButton(.harness, "Add harness")
                    Spacer(minLength: 0)
                }

                if store.visibleDevices.count <= 2 {
                    HStack(spacing: 10) {
                        ForEach(store.visibleDevices) { device in
                            deviceCard(device, snapshot: store.snapshot(device))
                        }
                    }
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 12)
            .padding(.bottom, 16)
            .background(.regularMaterial)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(store.visibleDevices) { device in
                        if store.visibleDevices.count > 2 {
                            deviceCard(device, snapshot: store.snapshot(device))
                        }
                        deviceSection(device, snapshot: store.snapshot(device))
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 18)
            }
        }
        .frame(minWidth: 580, minHeight: 430)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func deviceCard(_ device: Device, snapshot: DeviceSnapshot) -> some View {
        let connection: (label: String, tint: Color, detail: String)
        let feeds = store.feeds(device)
        let live = feeds.filter { if case .connected = store.snapshots[$0]?.state { return true }; return false }
        if store.recovering && feeds.contains(.windows) {
            connection = ("Reconnecting", .orange, "Checking the dashboard over SSH")
        } else {
            switch snapshot.state {
            case .checking:
                connection = ("Checking", .secondary, "Waiting for the first update")
            case .connected:
                connection = ("Connected", .green, "Source is reachable")
            case .notConfigured:
                connection = ("Not configured", .secondary, "A Windows host was not configured for this build")
            case .notDetected:
                connection = ("Not detected", .secondary, "No activity source detected for this selection")
            case .unavailable(let reason):
                let label = !live.isEmpty ? "Partial" : snapshot.updated == nil ? "Disconnected" : "Stale"
                connection = (label, .orange, reason)
            }
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: device.symbol)
                    .foregroundStyle(.indigo)
                    .accessibilityHidden(true)
                Text(device.rawValue)
                    .lineLimit(1)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 4)
                HStack(spacing: 5) {
                    Circle().fill(connection.tint).frame(width: 6, height: 6).accessibilityHidden(true)
                    Text(connection.label).font(.caption.weight(.medium))
                }
                .help(connection.detail)
            }
            Group {
                if let updated = snapshot.updated {
                    Text("Updated \(updated.formatted(.dateTime.hour().minute().second()))")
                } else if case .checking = snapshot.state {
                    Text("No update yet")
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            ForEach(feeds, id: \.self) { feed in
                if let part = store.snapshots[feed], case .unavailable(let reason) = part.state {
                    let name = store.harness?.rawValue ?? feed.harnesses.map(\.rawValue).joined(separator: " / ")
                    let time = part.updated?.formatted(.dateTime.hour().minute().second())
                    Text(name + (time.map { " stale · " + $0 } ?? " disconnected"))
                        .font(.caption).foregroundStyle(.orange).help(reason)
                }
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .activityCard(corner: 10)
    }

    private func deviceSection(_ device: Device, snapshot: DeviceSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("\(device.rawValue) chats")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(snapshot.chats.count, format: .number)
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.primary.opacity(0.07), in: .capsule)
                    .accessibilityLabel("\(snapshot.chats.count) chats")
            }
            if snapshot.chats.isEmpty {
                Text(emptyMessage(snapshot))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .activityCard(corner: 11)
            } else {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(snapshot.harnessGroups) { group in
                        let stale = store.feeds(device).contains { feed in
                            guard feed.harnesses.contains(group.id),
                                  case .unavailable = store.snapshots[feed]?.state else { return false }
                            return true
                        }
                        VStack(alignment: .leading, spacing: 9) {
                            if store.harness == nil {
                                HStack(spacing: 8) {
                                    Text(group.id.rawValue)
                                        .font(.headline)
                                        .foregroundStyle(.indigo)
                                    Text(group.chats.count == 1 ? "1 chat" : "\(group.chats.count) chats")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Rectangle().fill(.primary.opacity(0.1)).frame(height: 1)
                                }
                                .accessibilityElement(children: .combine)
                                .accessibilityAddTraits(.isHeader)
                            }
                            ForEach(group.chats) { chat in
                                ChatCard(chat: chat, stale: stale, showHarness: store.harness != nil)
                            }
                        }
                    }
                }
            }
        }
    }

    private func emptyMessage(_ snapshot: DeviceSnapshot) -> String {
        switch snapshot.state {
        case .unavailable: snapshot.updated == nil ? "No snapshot available" : "No active chats in available snapshots"
        case .notConfigured: "Windows activity is not configured for this build"
        case .notDetected: "No activity source detected for this selection"
        case .connected: "No active chats"
        case .checking: snapshot.updated == nil ? "Waiting for device" : "No active chats"
        }
    }
}

private struct ChatCard: View {
    let chat: Chat
    let stale: Bool
    let showHarness: Bool

    var body: some View {
        let agents = chat.agents.filter { !$0.isBatchTotal }
        let models = Set(agents.map(\.model).filter { !$0.isEmpty })
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }

        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(chat.title)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                        .help(chat.title)
                    Spacer(minLength: 0)
                    if showHarness {
                        Text(chat.harness.rawValue)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1).frame(maxWidth: 130, alignment: .trailing)
                            .help(chat.harness.rawValue)
                    }
                    if stale { Text("Stale").font(.caption).foregroundStyle(.orange) }
                    Text(agents.count == 1 ? "1 agent" : "\(agents.count) agents")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }

                if !models.isEmpty {
                    BadgeFlow {
                        ForEach(models, id: \.self) { model in
                            Text(model)
                                .font(.system(.caption2, design: .monospaced).weight(.medium))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .foregroundStyle(.indigo)
                                .background(.indigo.opacity(0.11), in: .rect(cornerRadius: 5))
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            ForEach(chat.agents) { agent in
                Divider().padding(.horizontal, 14)
                AgentRow(agent: agent)
            }
            if !chat.completedAgents.isEmpty {
                Divider().padding(.horizontal, 14)
                DisclosureGroup("Completed (\(chat.completedAgents.count))") {
                    ForEach(chat.completedAgents) { agent in
                        AgentRow(agent: agent)
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }
        }
        .activityCard(corner: 12)
    }
}

private struct AgentRow: View {
    let agent: Agent

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if agent.depth > 0 {
                Image(systemName: "arrow.turn.down.right")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(agent.label)
                    .font(.callout.weight(.semibold))
                if let nickname = agent.nickname, !nickname.isEmpty {
                    Text(nickname)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                BadgeFlow {
                    if !agent.model.isEmpty {
                        Text(agent.model)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }

                    if !agent.isBatchTotal {
                        let tint: Color = agent.working ? .green : .secondary
                        Label(agent.status.rawValue, systemImage: "circle.fill")
                            .font(.caption.weight(.medium))
                            .labelStyle(StatusLabelStyle(tint: tint))
                    }

                    ForEach(Array(agent.usage.enumerated()), id: \.offset) { _, usage in
                        Text(usage)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.primary.opacity(0.06), in: .rect(cornerRadius: 4))
                    }
                }
            }
        }
        .padding(.leading, CGFloat(1 + max(0, min(agent.depth, 8))) * 17)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private extension Agent {
    var isBatchTotal: Bool { label == "Batch total" && model.isEmpty }
}

private struct StatusLabelStyle: LabelStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.font(.system(size: 5)).foregroundStyle(tint)
            configuration.title
        }
    }
}

private extension View {
    func activityCard(corner: CGFloat) -> some View {
        background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: corner))
            .overlay(RoundedRectangle(cornerRadius: corner).strokeBorder(.primary.opacity(0.09)))
    }
}

private struct BadgeFlow: Layout {
    private let horizontalSpacing: CGFloat = 8
    private let verticalSpacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        positions(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = positions(width: bounds.width, subviews: subviews)
        for (subview, frame) in zip(subviews, layout.frames) {
            let origin = CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY)
            subview.place(at: origin, anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func positions(width: CGFloat, subviews: Subviews) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxX: CGFloat = 0

        for subview in subviews {
            let natural = subview.sizeThatFits(.unspecified)
            let size = natural.width > width
                ? subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
                : natural
            if x > 0 && x + size.width > width {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            maxX = max(maxX, x + size.width)
            rowHeight = max(rowHeight, size.height)
            x += size.width + horizontalSpacing
        }
        return (frames, CGSize(width: maxX, height: y + rowHeight))
    }
}
