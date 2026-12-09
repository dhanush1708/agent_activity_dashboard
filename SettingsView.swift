import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum SettingsPage {
    case overview
    case device
    case harness
}

@MainActor
struct SettingsView: View {
    @ObservedObject var store: ActivityStore
    @StateObject private var form: SourceForm

    init(store: ActivityStore, initial: SettingsPage) {
        self.store = store
        _form = StateObject(wrappedValue: SourceForm(initial: initial))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let editor = form.editor {
                ScrollView {
                    editorContent(editor)
                        .padding(24)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(editor)
                Divider()
                editorActions
            } else {
                ScrollView {
                    overview
                        .padding(24)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(minWidth: 570, idealWidth: 640, minHeight: 475, idealHeight: 550)
        .background(Color(nsColor: .windowBackgroundColor))
        .alert("Remove activity source?", isPresented: removalPresented, presenting: form.removal) { source in
            Button("Remove Source", role: .destructive) { store.remove(source) }
            Button("Cancel", role: .cancel) {}
        } message: { source in
            Text("\(source.harness) on \(source.device) will be removed from the dashboard.")
        }
        .onDisappear { form.cancelTest() }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: form.editor?.symbol ?? "link")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 37, height: 37)
                .background(.indigo.gradient, in: .rect(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(form.editor?.title ?? "Activity Sources")
                    .font(.system(size: 23, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(form.editor?.summary ?? "Manage the devices and harnesses shown on your dashboard.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(.regularMaterial)
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 10) {
                Button { form.show(.addDevice) } label: {
                    Label("Add Device…", systemImage: "desktopcomputer")
                }
                Button { form.show(.addHarness) } label: {
                    Label("Add Harness…", systemImage: "plus")
                }
            }
            .controlSize(.large)

            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Custom Sources")
                VStack(spacing: 0) {
                    if store.sources.isEmpty {
                        Text("Add a remote device or connect another coding harness to see its activity here.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    } else {
                        ForEach(store.sources) { source in
                            if source.id != store.sources.first?.id { Divider() }
                            sourceRow(source)
                        }
                    }
                }
                .settingsPanel()
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Built-in Sources")
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lock.circle")
                        .font(.system(size: 17))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Managed by Agent Activity Dashboard").fontWeight(.medium)
                        Text("The built-in Mac readers and Windows dashboard configured at installation are read-only in Settings.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(14)
                .settingsPanel()
            }
        }
        .font(.callout)
    }

    private func sourceRow(_ source: CustomSource) -> some View {
        HStack(spacing: 12) {
            Image(systemName: source.kind.settingsSymbol)
                .foregroundStyle(.indigo)
                .frame(width: 21)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(source.harness) on \(source.device)")
                    .fontWeight(.medium)
                    .lineLimit(2)
                Text(source.kind.settingsTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            Button("Edit…") { form.show(.edit(source.id), source: source) }
                .accessibilityLabel("Edit \(source.harness) on \(source.device)")
            Button(role: .destructive) { form.removal = source } label: {
                Image(systemName: "trash")
            }
            .help("Remove Source")
            .accessibilityLabel("Remove \(source.harness) on \(source.device)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func editorContent(_ editor: SourceForm.Editor) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                if editor == .addDevice {
                    GridRow {
                        fieldLabel("Device name")
                        TextField("Device name", text: $form.draft.device, prompt: Text("Studio PC"))
                            .labelsHidden()
                    }
                } else {
                    GridRow {
                        fieldLabel("Device")
                        Picker("Device", selection: deviceSelection) {
                            ForEach(deviceNames, id: \.self) { name in
                                Text(name).tag(DeviceChoice.named(name))
                            }
                            if editor.allowsNewDevice {
                                Divider()
                                Text("New device…").tag(DeviceChoice.new)
                            }
                        }
                        .labelsHidden()
                    }
                    if form.choosingNewDevice {
                        GridRow {
                            fieldLabel("Device name")
                            TextField("Device name", text: $form.draft.device, prompt: Text("Studio PC"))
                                .labelsHidden()
                        }
                    }
                }
                GridRow {
                    fieldLabel("Harness name")
                    TextField("Harness name", text: $form.draft.harness, prompt: Text("Name shown in the dashboard"))
                        .labelsHidden()
                }
                if editor != .addDevice {
                    GridRow {
                        fieldLabel("Source type")
                        Picker("Source type", selection: kindSelection) {
                            ForEach(availableKinds, id: \.self) { kind in
                                Label(kind.settingsTitle, systemImage: kind.settingsSymbol).tag(kind)
                            }
                        }
                        .labelsHidden()
                    }
                }
                if form.draft.kind == .file {
                    GridRow {
                        fieldLabel("JSON file")
                        HStack(spacing: 8) {
                            TextField("JSON file path", text: $form.draft.location, prompt: Text("Path to activity.json"))
                                .labelsHidden()
                            Button("Choose…", action: chooseFile)
                        }
                    }
                } else if form.draft.kind == .https {
                    GridRow {
                        fieldLabel("HTTPS URL")
                        TextField("HTTPS URL", text: $form.draft.location, prompt: Text("https://example.com/activity"))
                            .labelsHidden()
                    }
                    Text("Enter a direct HTTPS URL that returns activity JSON. You can use a private Tailscale Serve URL ending in `/api/activity`. Leave credentials out of the URL.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .settingsPanel()

            if let feedback = form.feedback { feedbackRow(feedback) }

            if form.draft.kind == .pi {
                piInstructions
            } else {
                jsonInstructions
            }
        }
        .font(.callout)
    }

    private var editorActions: some View {
        HStack(spacing: 10) {
            Button("Cancel", action: form.closeEditor)
                .keyboardShortcut(.cancelAction)
            Spacer()
            if form.isTesting {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Testing the source")
            }
            Button("Test Connection") { form.test(using: store) }
                .disabled(form.isTesting)
            Button("Save Source") { form.save(using: store) }
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 13)
        .background(.regularMaterial)
    }

    private var jsonInstructions: some View {
        DisclosureGroup("Activity JSON format", isExpanded: $form.showFormat) {
            VStack(alignment: .leading, spacing: 11) {
                Text("Include an ISO 8601 updatedAt timestamp and a chats array. Give each chat a stable ID and set its status to working or waiting. Use an empty chats array when there is no activity.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(Self.jsonExample)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.primary.opacity(0.04), in: .rect(cornerRadius: 6))
            }
            .padding(.top, 9)
        }
        .padding(14)
        .settingsPanel()
    }

    private var piInstructions: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Pi Activity Extension").fontWeight(.semibold)
            Text("Install the bundled extension, then restart Pi. Start a turn in Pi to write activity to the local directory below.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(SourceForm.piDirectory)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
            Button("Install Pi Extension", action: form.installPi)
            if let feedback = form.piFeedback { feedbackRow(feedback) }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsPanel()
    }

    private func feedbackRow(_ feedback: SourceForm.Feedback) -> some View {
        Label {
            Text(feedback.message)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: feedback.symbol)
                .foregroundStyle(feedback.tint)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title).foregroundStyle(.secondary).accessibilityHidden(true)
    }

    private var deviceNames: [String] {
        store.devices.map(\.rawValue)
    }

    private var availableKinds: [SourceKind] {
        !form.choosingNewDevice && form.draft.device == "Mac" ? SourceKind.allCases : [.https]
    }

    private var deviceSelection: Binding<DeviceChoice> {
        Binding(
            get: { form.choosingNewDevice ? .new : .named(form.draft.device) },
            set: { form.selectDevice($0) }
        )
    }

    private var kindSelection: Binding<SourceKind> {
        Binding(get: { form.draft.kind }, set: { form.selectKind($0) })
    }

    private var removalPresented: Binding<Bool> {
        Binding(get: { form.removal != nil }, set: { if !$0 { form.removal = nil } })
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.title = "Choose an Activity JSON File"
        panel.prompt = "Choose"
        panel.allowedContentTypes = [.json]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        let choose: (NSApplication.ModalResponse) -> Void = { result in
            if result == .OK, let url = panel.url { form.draft.location = url.path }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: choose)
        } else {
            panel.begin(completionHandler: choose)
        }
    }

    private static let jsonExample = """
        {
          "updatedAt": "2026-12-09T00:00:00Z",
          "chats": [
            {
              "id": "1",
              "title": "Build",
              "model": "demo",
              "status": "working",
              "tokens": 150
            }
          ]
        }
        """
}

private enum DeviceChoice: Hashable {
    case named(String)
    case new
}

@MainActor
private final class SourceForm: ObservableObject {
    enum Editor: Hashable {
        case addDevice
        case addHarness
        case edit(UUID)

        var title: String {
            switch self {
            case .addDevice: "Add Device"
            case .addHarness: "Add Harness"
            case .edit: "Edit Source"
            }
        }

        var summary: String {
            switch self {
            case .addDevice: "Connect a named device to its HTTPS activity endpoint."
            case .addHarness: "Choose a device and connect a coding harness to it."
            case .edit: "Update the device, harness name, or connection details."
            }
        }

        var symbol: String {
            switch self {
            case .addDevice: "desktopcomputer"
            case .addHarness: "plus"
            case .edit: "slider.horizontal.3"
            }
        }

        var allowsNewDevice: Bool {
            if case .edit = self { return true }
            return false
        }
    }

    struct Feedback {
        enum Kind {
            case success, information, error
        }

        let message: String
        var kind = Kind.success

        var symbol: String {
            switch kind {
            case .success: "checkmark.circle.fill"
            case .information: "info.circle"
            case .error: "exclamationmark.circle.fill"
            }
        }

        var tint: Color {
            switch kind {
            case .success: .green
            case .information: .secondary
            case .error: .orange
            }
        }
    }

    static let piDirectory = "~/.pi/agent/agent-activity"

    @Published private(set) var editor: Editor?
    @Published var draft = CustomSource() {
        didSet {
            if draft != oldValue { cancelTest() }
        }
    }
    @Published var showFormat = false
    @Published private(set) var choosingNewDevice = false
    @Published var removal: CustomSource?
    @Published private(set) var feedback: Feedback?
    @Published private(set) var piFeedback: Feedback?
    @Published private(set) var isTesting = false

    private var testTask: Task<Void, Never>?

    init(initial: SettingsPage) {
        switch initial {
        case .overview: break
        case .device: show(.addDevice)
        case .harness: show(.addHarness)
        }
    }

    func show(_ editor: Editor, source: CustomSource? = nil) {
        cancelTest()
        draft = source ?? (editor == .addDevice ? CustomSource(device: "", harness: "Codex", kind: .https) : CustomSource())
        choosingNewDevice = editor == .addDevice
        showFormat = false
        piFeedback = nil
        self.editor = editor
    }

    func closeEditor() {
        cancelTest()
        editor = nil
    }

    func selectDevice(_ choice: DeviceChoice) {
        switch choice {
        case .named(let name):
            choosingNewDevice = false
            draft.device = name
        case .new:
            choosingNewDevice = true
            draft.device = ""
        }
        if draft.device != "Mac" { selectKind(.https) }
    }

    func selectKind(_ kind: SourceKind) {
        guard draft.kind != kind else { return }
        var source = draft
        if kind == .pi && source.harness.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            source.harness = "Pi"
        }
        source.kind = kind
        source.location = kind == .pi ? Self.piDirectory : ""
        draft = source
        piFeedback = nil
    }

    func save(using store: ActivityStore) {
        guard hasAvailableDeviceName(using: store) else { return }
        do {
            try store.save(draft)
            closeEditor()
        } catch {
            feedback = Feedback(message: error.localizedDescription, kind: .error)
        }
    }

    func test(using store: ActivityStore) {
        cancelTest()
        guard hasAvailableDeviceName(using: store) else { return }
        let source = draft
        do {
            try store.validate(source)
        } catch {
            feedback = Feedback(message: error.localizedDescription, kind: .error)
            return
        }

        isTesting = true
        if source.kind == .file {
            feedback = Feedback(message: "Reading the file… If macOS asks for access, you can use Choose… to select the file directly.", kind: .information)
        }
        testTask = Task { [weak self] in
            let result: Feedback
            do {
                let chats = try await CustomReader.read(source)
                switch chats.count {
                case 0 where source.kind == .pi:
                    result = Feedback(message: "No recent Pi activity found. Start a turn in Pi and test again.", kind: .information)
                case 0: result = Feedback(message: "Source is readable. No active chats were returned.")
                case 1: result = Feedback(message: "Source is readable. Found 1 chat.")
                default: result = Feedback(message: "Source is readable. Found \(chats.count) chats.")
                }
            } catch {
                result = Feedback(message: error.localizedDescription, kind: .error)
            }
            guard !Task.isCancelled else { return }
            self?.feedback = result
            self?.isTesting = false
            self?.testTask = nil
        }
    }

    func cancelTest() {
        testTask?.cancel()
        testTask = nil
        isTesting = false
        feedback = nil
    }

    func installPi() {
        do {
            try CustomReader.installPi()
            piFeedback = Feedback(message: "The activity extension is installed. Restart Pi to load it.")
        } catch {
            piFeedback = Feedback(message: error.localizedDescription, kind: .error)
        }
    }

    private func hasAvailableDeviceName(using store: ActivityStore) -> Bool {
        if choosingNewDevice && store.devices.contains(where: { $0.rawValue.caseInsensitiveCompare(draft.device) == .orderedSame }) {
            feedback = Feedback(message: "That device name is already in use. Choose a different name.", kind: .error)
            return false
        }
        return true
    }
}

private extension SourceKind {
    var settingsTitle: String {
        switch self {
        case .file: "Local JSON File"
        case .https: "HTTPS Dashboard"
        case .pi: "Pi (local extension)"
        }
    }

    var settingsSymbol: String {
        switch self {
        case .file: "doc.text"
        case .https: "network"
        case .pi: "terminal"
        }
    }
}

private extension View {
    func settingsPanel() -> some View {
        background(.primary.opacity(0.035), in: .rect(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(.primary.opacity(0.09))
                    .allowsHitTesting(false)
            }
    }
}
