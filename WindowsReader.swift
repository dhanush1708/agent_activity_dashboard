import Foundation

enum WindowsReader {
    static func shouldRecover(_ error: Error) -> Bool {
        if let url = error as? URLError {
            return [.cannotConnectToHost, .timedOut, .networkConnectionLost, .badServerResponse].contains(url.code)
        }
        if case FeedError.httpStatus(let status) = error { return [502, 503, 504].contains(status) }
        return false
    }

    static func read() async throws -> (chats: [Chat], updated: Date) {
        guard let configuration = WindowsConfiguration.current else { throw FeedError.notConfigured }
        let request = URLRequest(url: configuration.activityURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        let (data, response) = try await URLSession.shared.data(for: request, delegate: NoRedirects())
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else { throw FeedError.httpStatus(http.statusCode) }
        try Task.checkCancellation()
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> (chats: [Chat], updated: Date) {
        let feed = try JSONDecoder().decode(Feed.self, from: data)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fractionalDate = formatter.date(from: feed.updatedAt)
        formatter.formatOptions = .withInternetDateTime
        guard let updated = fractionalDate ?? formatter.date(from: feed.updatedAt) else {
            throw FeedError.invalidTimestamp
        }
        let chats = feed.chats.enumerated().compactMap { index, node in
            node.chat(id: node.id ?? "windows/\(node.kind ?? "chat")/\(index)")
        }
        return (chats, updated)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private struct Feed: Decodable {
        let updatedAt: String
        let chats: [Node]
    }

    private struct Node: Decodable {
        let id: String?
        let title: String?
        let kind: String?
        let status: String?
        let taskName: String?
        let name: String?
        let model: String?
        let tokens: Int?
        let lastReportedTokens: Int?
        let reportedUsage: BatchUsage?
        let agents: [Node]?

        var label: String {
            if let taskName {
                let task = taskName.replacingOccurrences(of: "[_-]+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let first = task.first { return first.uppercased() + task.dropFirst() }
            }
            if let name, !name.isEmpty { return name }
            return kind == "worker" ? "Worker" : "Sub-agent"
        }

        func chat(id: String) -> Chat? {
            let rows: [Agent]
            if kind == "workerGroup" {
                let workers = childRows(parentID: id, depth: 0)
                rows = reportedUsage.map { [$0.row(id: "\(id)/usage")] + workers } ?? workers
            } else {
                rows = activeRows(id: id, depth: 0, root: true)
            }
            guard !rows.isEmpty else { return nil }
            let displayTitle = title.flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled chat"
            return Chat(id: id, title: displayTitle, agents: rows, harness: kind == "workerGroup" ? .applyPilot : .codex)
        }

        private func childRows(parentID: String, depth: Int) -> [Agent] {
            let sorted = (agents ?? []).sorted { left, right in
                let labelOrder = left.label.localizedCaseInsensitiveCompare(right.label)
                if labelOrder != .orderedSame { return labelOrder == .orderedAscending }
                let nameOrder = (left.name ?? "").localizedCaseInsensitiveCompare(right.name ?? "")
                if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
                return (left.id ?? "") < (right.id ?? "")
            }
            return sorted.enumerated().flatMap { index, child in
                child.activeRows(id: child.id ?? "\(parentID)/\(index)", depth: depth)
            }
        }

        private func activeRows(id: String, depth: Int, root: Bool = false) -> [Agent] {
            let descendants = childRows(parentID: id, depth: depth + 1)
            let working = status == "working"
            let isWorker = kind == "worker"
            let waiting = status == "waiting"
            guard working || waiting || (isWorker && status == "idle") || !descendants.isEmpty else { return [] }

            let label = root ? "Root agent" : self.label
            let nickname = taskName != nil && name != taskName && name != label ? name : nil
            let tokenCount = isWorker ? lastReportedTokens : tokens
            let usage: [String]
            if let tokenCount, tokenCount >= 0 {
                let scope = isWorker ? "in last reported attempt" : "this turn"
                usage = ["\(tokenCount.formatted()) tokens \(scope)"]
            } else {
                usage = []
            }
            let displayModel = model.flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown"
            let agent = Agent(id: id, label: label, nickname: nickname, model: displayModel,
                              status: working ? .working : (waiting ? .waiting : .idle), depth: depth, usage: usage)
            return [agent] + descendants
        }
    }

    private struct BatchUsage: Decodable {
        let tokens: Int
        let attempts: Int
        let cachedInput: Int?

        func row(id: String) -> Agent {
            var details = "No usage reported yet"
            if attempts > 0 {
                let attemptLabel = attempts == 1 ? "attempt" : "attempts"
                details = "\(tokens.formatted()) tokens · \(attempts.formatted()) \(attemptLabel) with usage"
                if let cachedInput, cachedInput > 0 {
                    details += " · \(cachedInput.formatted()) cached input tokens"
                }
            }
            return Agent(id: id, label: "Batch total", nickname: nil, model: "", status: .idle,
                         depth: 0, usage: [details])
        }
    }

    private enum FeedError: LocalizedError {
        case notConfigured
        case httpStatus(Int)
        case invalidTimestamp

        var errorDescription: String? {
            switch self {
            case .notConfigured: "The Windows host is not configured."
            case .httpStatus(let status): "Windows feed returned HTTP \(status)."
            case .invalidTimestamp: "Windows feed returned an invalid update time."
            }
        }
    }
}
