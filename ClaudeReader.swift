import Darwin
import Foundation

actor ClaudeReader {
    private let home: URL
    private var logs: [URL: Transcript] = [:]

    init(home: URL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
                        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").path)) {
        self.home = home
    }

    func read() throws -> [Chat] {
        let registry = home.appendingPathComponent("sessions", isDirectory: true)
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(at: registry, includingPropertiesForKeys: nil)
        } catch CocoaError.fileReadNoSuchFile {
            logs.removeAll()
            return []
        }

        var used = Set<URL>()
        var chats: [(chat: Chat, activity: Date)] = []
        var sessions = Set<String>()
        for entry in entries {
            try Task.checkCancellation()
            guard entry.pathExtension == "json",
                  let pid = Int32(entry.deletingPathExtension().lastPathComponent),
                  let data = try? Data(contentsOf: entry),
                  let session = try? JSONDecoder().decode(Session.self, from: data),
                  pid == session.pid, session.isLive, UUID(uuidString: session.sessionId) != nil,
                  !sessions.contains(session.sessionId),
                  let url = transcriptURL(for: session),
                  let root = try transcript(at: url, used: &used),
                  let since = root.turnStartedAt, since >= session.started.addingTimeInterval(-1)
            else { continue }

            sessions.insert(session.sessionId)
            guard root.phase != .idle || root.calls.values.contains(where: { !$0.finished }) else { continue }
            var agentList = [root.agent(id: session.sessionId, label: "Root agent", depth: 0)]
            var activeChild = false
            if !root.calls.isEmpty {
                let sources = try agentSources(for: url)
                var claimed = Set<String>()
                activeChild = try appendAgents(in: root, sources: sources, session: session, depth: 1,
                                               claimed: &claimed, used: &used, agents: &agentList)
            }
            guard root.phase != .idle || activeChild else { continue }
            let title = [root.title, session.name, root.suggestedTitle, URL(fileURLWithPath: session.cwd).lastPathComponent]
                .compactMap { $0.flatMap(Self.caption) }.first ?? "Claude Code"
            chats.append((Chat(id: session.sessionId, title: title, agents: agentList, harness: .claude), since))
        }
        logs = logs.filter { used.contains($0.key) }
        return chats.sorted { $0.activity > $1.activity }.map(\.chat)
    }

    private struct Session: Decodable {
        let pid: Int32
        let sessionId: String
        let cwd: String
        let startedAt: Double
        let name: String?

        var started: Date { Date(timeIntervalSince1970: startedAt / 1_000) }

        var isLive: Bool {
            guard pid > 0, startedAt.isFinite else { return false }
            var process = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &process, size) == size,
                  process.pbi_status != SZOMB else { return false }
            let launch = Double(process.pbi_start_tvsec) + Double(process.pbi_start_tvusec) / 1_000_000
            // Registration happens after launch. A newer process may have reused the PID.
            return launch <= startedAt / 1_000 + 0.001
        }
    }

    private func transcriptURL(for session: Session) -> URL? {
        let projects = home.appendingPathComponent("projects", isDirectory: true)
        let cwd = session.cwd.precomposedStringWithCanonicalMapping
        let folder = String(decoding: cwd.utf16.prefix(200).map { unit -> UInt16 in
            switch unit {
            case 48...57, 65...90, 97...122: unit
            default: 45
            }
        }, as: UTF16.self)
        let filename = session.sessionId + ".jsonl"
        let expected = projects.appendingPathComponent(folder).appendingPathComponent(filename)
        let files = FileManager.default
        if files.fileExists(atPath: expected.path) { return expected }
        // Resumed sessions can live in a different project, and Claude hashes long project names.
        let folders = (try? files.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
        return folders.lazy.map { $0.appendingPathComponent(filename) }.first { files.fileExists(atPath: $0.path) }
    }

    private struct Source {
        let id: String
        let url: URL
        let label: String?
        let date: Date?
    }

    private func agentSources(for transcript: URL) throws -> [Source] {
        let folder = transcript.deletingPathExtension().appendingPathComponent("subagents", isDirectory: true)
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys,
                                                        options: [.skipsHiddenFiles]) else { return [] }
        var sources: [Source] = []
        for case let file as URL in files {
            try Task.checkCancellation()
            let name = file.deletingPathExtension().lastPathComponent
            guard file.pathExtension == "jsonl", name.hasPrefix("agent-"),
                  let info = try? file.resourceValues(forKeys: Set(keys)), info.isRegularFile == true else { continue }
            let metadataURL = file.deletingPathExtension().appendingPathExtension("meta.json")
            let metadata = (try? Data(contentsOf: metadataURL)).flatMap(Self.dictionary)
            let label = metadata?["description"] as? String
            sources.append(Source(id: String(name.dropFirst(6)), url: file, label: label,
                                  date: info.contentModificationDate))
        }
        return sources
    }

    private func appendAgents(in parent: Transcript, sources: [Source], session: Session, depth: Int,
                              claimed: inout Set<String>, used: inout Set<URL>, agents: inout [Agent]) throws -> Bool {
        var active = false
        for call in parent.calls.values.sorted(by: { $0.id < $1.id }) {
            try Task.checkCancellation()
            var source = sources.first { $0.id == call.agentId }
            if source == nil, !call.finished, let since = parent.turnStartedAt, let description = call.description {
                let matches = sources.filter {
                    !claimed.contains($0.id) && $0.label == description && ($0.date ?? .distantPast) >= since
                }
                if matches.count == 1 { source = matches.first }
            }
            let identifier = call.agentId ?? source?.id ?? call.id
            guard claimed.insert(identifier).inserted else { continue }
            let id = "\(session.sessionId)/\(identifier)"
            let label = Self.caption(call.description ?? "") ?? call.agentType ?? "Sub-agent"
            let recorded = try source.flatMap { try transcript(at: $0.url, used: &used) }
            var activity = recorded ?? Transcript()
            if call.finished {
                activity.phase = .idle
            } else if !activity.observedActivity {
                activity.phase = .running
            }
            let index = agents.endIndex
            agents.append(activity.agent(id: id, label: label, depth: depth, model: call.model,
                                         totalTokens: call.totalTokens))
            var branchActive = activity.phase != .idle
            if let recorded {
                if try appendAgents(in: recorded, sources: sources, session: session, depth: depth + 1,
                                    claimed: &claimed, used: &used, agents: &agents) {
                    branchActive = true
                }
            }
            if branchActive { active = true }
            if call.fromEarlierTurn && !branchActive { agents.removeSubrange(index...) }
        }
        return active
    }

    private func transcript(at url: URL, used: inout Set<URL>) throws -> Transcript? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0, info.st_size >= 0 else { return nil }
        used.insert(url)
        var result = logs[url] ?? Transcript()
        let size = UInt64(info.st_size)
        if result.inode != info.st_ino || result.device != info.st_dev || result.offset > size ||
            (result.offset == size && (result.modified.tv_sec != info.st_mtimespec.tv_sec ||
                                       result.modified.tv_nsec != info.st_mtimespec.tv_nsec)) {
            result = Transcript(inode: info.st_ino, device: info.st_dev,
                                isRoot: !url.lastPathComponent.hasPrefix("agent-"))
            // The end of a large existing log has the current turn and title metadata.
            result.offset = size > 4 * 1_024 * 1_024 ? size - 4 * 1_024 * 1_024 : 0
            result.skipLine = result.offset > 0
        }
        result.modified = info.st_mtimespec
        do {
            try result.read(file, to: size)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
        logs[url] = result
        return result
    }

    private static func dictionary(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func caption(_ text: String) -> String? {
        let title = text.prefix(200).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return title.isEmpty ? nil : String(title.prefix(120))
    }

    private struct Call {
        let id: String
        let description: String?
        let agentType: String?
        let model: String?
        var agentId: String?
        var background = false
        var finished = false
        var fromEarlierTurn = false
        var totalTokens: Int?
    }

    private struct Transcript {
        enum Phase { case idle, running, waiting }

        var inode: ino_t = 0
        var device: dev_t = 0
        var isRoot = false
        var offset: UInt64 = 0
        var modified = timespec()
        var remainder = Data()
        var skipLine = false
        var turnStartedAt: Date?
        var observedActivity = false
        var phase = Phase.idle
        var title: String?
        var suggestedTitle: String?
        var model: String?
        var calls: [String: Call] = [:]
        var usage: [String: Int] = [:]
        var questions = Set<String>()

        mutating func read(_ file: FileHandle, to limit: UInt64) throws {
            guard offset < limit else { return }
            try file.seek(toOffset: offset)
            while offset < limit {
                try Task.checkCancellation()
                guard let chunk = try file.read(upToCount: Int(min(limit - offset, 65_536))), !chunk.isEmpty else { return }
                offset += UInt64(chunk.count)
                remainder.append(chunk)
                var start = remainder.startIndex
                while let end = remainder[start...].firstIndex(of: 10) {
                    if !skipLine { consume(remainder[start..<end]) }
                    skipLine = false
                    start = remainder.index(after: end)
                }
                remainder = Data(remainder[start...])
                if remainder.count > 4 * 1_024 * 1_024 {
                    remainder.removeAll()
                    skipLine = true
                }
            }
        }

        private mutating func consume(_ line: Data) {
            guard let event = ClaudeReader.dictionary(line), let type = event["type"] as? String else { return }
            if isRoot && event["isSidechain"] as? Bool == true { return }
            switch type {
            case "custom-title":
                title = event["customTitle"] as? String
            case "ai-title":
                suggestedTitle = event["aiTitle"] as? String
            case "last-prompt":
                if suggestedTitle == nil, let prompt = event["lastPrompt"] as? String, !prompt.hasPrefix("<") {
                    suggestedTitle = ClaudeReader.caption(prompt)
                }
            case "progress":
                if let tool = event["parentToolUseID"] as? String, let data = event["data"] as? [String: Any],
                   data["type"] as? String == "agent_progress", let id = data["agentId"] as? String {
                    calls[tool]?.agentId = id
                }
            case "system":
                if event["subtype"] as? String == "turn_duration" {
                    phase = .idle
                } else if event["subtype"] as? String == "task_notification",
                          let id = event["task_id"] as? String {
                    finishTask(id)
                }
            case "user", "assistant":
                guard let message = event["message"] as? [String: Any] else { return }
                let blocks = message["content"] as? [[String: Any]] ?? []
                if type == "user" {
                    consumeUser(event, message: message, blocks: blocks)
                } else {
                    consumeAssistant(event, message: message, blocks: blocks)
                }
            default:
                break
            }
        }

        private mutating func consumeUser(_ event: [String: Any], message: [String: Any],
                                          blocks: [[String: Any]]) {
            let results = blocks.filter { $0["type"] as? String == "tool_result" }
            if !results.isEmpty {
                let result = event["toolUseResult"] as? [String: Any]
                for block in results {
                    guard let id = block["tool_use_id"] as? String else { continue }
                    questions.remove(id)
                    if let result {
                        if let agentId = result["agentId"] as? String { calls[id]?.agentId = agentId }
                        calls[id]?.background = result["status"] as? String == "async_launched"
                        calls[id]?.totalTokens = result["totalTokens"] as? Int
                    }
                    if calls[id]?.background == false { calls[id]?.finished = true }
                }
                phase = questions.isEmpty ? .running : .waiting
                return
            }

            let text = (message["content"] as? String) ?? blocks.compactMap { $0["text"] as? String }.first ?? ""
            if text.hasPrefix("[Request interrupted by user") {
                phase = .idle
                calls = calls.filter { $0.value.background }
                return
            }
            if text.hasPrefix("<task-notification>"), let start = text.range(of: "<task-id>"),
               let end = text.range(of: "</task-id>"), start.upperBound <= end.lowerBound {
                finishTask(String(text[start.upperBound..<end.lowerBound]))
                return
            }
            guard event["isMeta"] as? Bool != true, !text.hasPrefix("<local-command"),
                  !text.hasPrefix("<command-name>") else { return }

            turnStartedAt = Self.timestamp(event["timestamp"] as? String)
            observedActivity = true
            phase = .running
            if suggestedTitle == nil { suggestedTitle = ClaudeReader.caption(text) }
            usage.removeAll(keepingCapacity: true)
            questions.removeAll(keepingCapacity: true)
            calls = calls.filter { $0.value.background && !$0.value.finished }
            for id in Array(calls.keys) { calls[id]?.fromEarlierTurn = true }
        }

        private mutating func consumeAssistant(_ event: [String: Any], message: [String: Any],
                                               blocks: [[String: Any]]) {
            observedActivity = true
            if turnStartedAt == nil { turnStartedAt = Self.timestamp(event["timestamp"] as? String) }
            if let name = message["model"] as? String, !name.hasPrefix("<") { model = name }
            if let id = message["id"] as? String, let tokens = message["usage"] as? [String: Any] {
                let count = ["input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
                    .compactMap { tokens[$0] as? Int }.reduce(0, +)
                if count > 0 { usage[id] = max(usage[id] ?? 0, count) }
            }
            for block in blocks where block["type"] as? String == "tool_use" {
                guard let id = block["id"] as? String, let name = block["name"] as? String else { continue }
                if name == "AskUserQuestion" || name == "ExitPlanMode" { questions.insert(id) }
                if name == "Agent" || name == "Task", calls[id] == nil {
                    let input = block["input"] as? [String: Any]
                    calls[id] = Call(id: id, description: input?["description"] as? String,
                                     agentType: input?["subagent_type"] as? String, model: input?["model"] as? String)
                }
            }
            let stop = message["stop_reason"] as? String
            if event["isApiErrorMessage"] as? Bool == true ||
                ["end_turn", "stop_sequence", "max_tokens", "refusal"].contains(stop ?? "") {
                phase = .idle
                calls = calls.filter { $0.value.background || $0.value.finished }
            } else {
                phase = questions.isEmpty ? .running : .waiting
            }
        }

        private mutating func finishTask(_ id: String) {
            if let tool = calls.keys.first(where: { calls[$0]?.agentId == id }) {
                calls[tool]?.finished = true
            }
        }

        func agent(id: String, label: String, depth: Int, model fallback: String? = nil,
                   totalTokens: Int? = nil) -> Agent {
            let count = totalTokens ?? usage.values.reduce(0, +)
            let details = count > 0 ? ["Current turn: \(count.formatted()) tokens"] : []
            return Agent(id: id, label: label, nickname: nil, model: model ?? fallback ?? "Unknown",
                         working: phase == .running, depth: depth, usage: details)
        }

        private static func timestamp(_ string: String?) -> Date? {
            guard let string else { return nil }
            return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(string))
                ?? (try? Date.ISO8601FormatStyle().parse(string))
        }
    }
}
