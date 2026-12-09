import Foundation

enum SourceKind: String, Codable, CaseIterable, Sendable {
    case file, https, pi
}

struct CustomSource: Identifiable, Codable, Hashable, Sendable {
    var id = UUID()
    var device = "Mac"
    var harness = ""
    var kind = SourceKind.file
    var location = ""
}

enum CustomReader {
    private static let piDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".pi/agent", isDirectory: true)
    private static let piFileLifetime: TimeInterval = 30

    static func validate(_ source: CustomSource) throws {
        switch source.kind {
        case .file: _ = try fileURL(source.location)
        case .https: _ = try endpointURL(source.location)
        case .pi: break
        }
    }

    static func read(_ source: CustomSource) async throws -> [Chat] {
        try await snapshot(source).chats
    }

    static func snapshot(_ source: CustomSource) async throws -> (chats: [Chat], updated: Date) {
        try Task.checkCancellation()
        let data: Data
        switch source.kind {
        case .file:
            let file = try fileURL(source.location).resolvingSymlinksInPath()
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw ReaderError.invalidFile
            }
            data = try Data(contentsOf: file)
        case .https:
            data = try await download(from: endpointURL(source.location))
        case .pi:
            let now = Date()
            let directory = piDirectory.appendingPathComponent("agent-activity", isDirectory: true)
            return (try readPi(source, in: directory, now: now), now)
        }

        let feed = try decode(data)
        try Task.checkCancellation()
        return (namespaced(feed.chats, source: source), feed.updated)
    }

    static func readPi(_ source: CustomSource, in directory: URL, now: Date) throws -> [Chat] {
        let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(resourceKeys), options: .skipsHiddenFiles
            )
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch CocoaError.fileNoSuchFile {
            return []
        }

        let cutoff = now.addingTimeInterval(-piFileLifetime)
        var chats: [Chat] = []
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            try Task.checkCancellation()
            guard file.pathExtension == "json",
                  let metadata = try? file.resourceValues(forKeys: resourceKeys), metadata.isRegularFile == true,
                  let modified = metadata.contentModificationDate, modified >= cutoff else { continue }
            guard let data = try? Data(contentsOf: file), let feed = try? decode(data), feed.updated >= cutoff else { continue }
            chats += namespaced(feed.chats, source: source, process: file.lastPathComponent)
        }
        try Task.checkCancellation()
        return chats
    }

    static func installPi() throws {
        guard let resource = Bundle.main.url(forResource: "agent-activity", withExtension: "ts") else {
            throw ReaderError.missingPiResource
        }
        let extensions = piDirectory.appendingPathComponent("extensions", isDirectory: true)
        try installPi(from: resource, in: extensions)
    }

    static func installPi(from resource: URL, in directory: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent("agent-activity.ts")
        do {
            try manager.copyItem(at: resource, to: destination)
        } catch CocoaError.fileWriteFileExists {
            let installed = destination.resolvingSymlinksInPath()
            guard try installed.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  try Data(contentsOf: installed) == Data(contentsOf: resource) else {
                throw ReaderError.invalidPiDestination
            }
        }
    }

    private static func namespaced(_ chats: [Chat], source: CustomSource, process: String? = nil) -> [Chat] {
        let harness = Harness(rawValue: source.harness)
        let namespace = ["custom", source.id.uuidString, process].compactMap { $0 }.joined(separator: "/")
        return chats.map { Chat(id: "\(namespace)/\($0.id)", title: $0.title, agents: $0.agents, harness: harness) }
    }

    private static func fileURL(_ location: String) throws -> URL {
        let path = (location as NSString).expandingTildeInPath
        guard path.hasPrefix("/"), !path.contains("\0") else { throw ReaderError.invalidFile }
        return URL(fileURLWithPath: path)
    }

    private static func endpointURL(_ location: String) throws -> URL {
        let invalidCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            .union(CharacterSet(charactersIn: "\\"))
        let invalidHostCharacters = invalidCharacters.union(CharacterSet(charactersIn: "#/?@%"))
        guard location.rangeOfCharacter(from: invalidCharacters) == nil,
              let components = URLComponents(string: location), components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty, host.rangeOfCharacter(from: invalidHostCharacters) == nil,
              components.port.map({ (1...65_535).contains($0) }) ?? true,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil, let url = components.url else {
            throw ReaderError.invalidEndpoint
        }
        return url
    }

    private static func download(from url: URL) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 5
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: EndpointDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else { throw ReaderError.httpStatus(http.statusCode) }
        return data
    }

    private static func decode(_ data: Data) throws -> (chats: [Chat], updated: Date) {
        _ = try JSONDecoder().decode(ActivityShape.self, from: data)
        return try WindowsReader.decode(data)
    }

    private struct ActivityShape: Decodable {
        let chats: [ActivityNode]
    }

    private struct ActivityNode: Decodable {
        private enum CodingKeys: CodingKey { case status, kind, agents }
        private static let supportedStatuses: Set<String> = [
            "working", "waiting", "idle", "done", "complete", "completed", "failed", "canceled", "cancelled", "aborted"
        ]

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let status = try values.decodeIfPresent(String.self, forKey: .status)
            let kind = try values.decodeIfPresent(String.self, forKey: .kind)
            let agents = try values.decodeIfPresent([ActivityNode].self, forKey: .agents) ?? []
            if let status {
                guard Self.supportedStatuses.contains(status) else { throw ReaderError.invalidStatus }
            } else if kind != "workerGroup" && agents.isEmpty {
                throw ReaderError.invalidFeed
            }
        }
    }

    private final class EndpointDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let isServerTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            completionHandler(isServerTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }
    }

    private enum ReaderError: LocalizedError {
        case invalidFile, invalidEndpoint, invalidFeed, invalidStatus, missingPiResource, invalidPiDestination, httpStatus(Int)

        var errorDescription: String? {
            switch self {
            case .invalidFile: "Choose an absolute path to a local activity JSON file."
            case .invalidEndpoint: "Enter an HTTPS URL without credentials, a query, or a fragment."
            case .invalidFeed: "The JSON does not describe dashboard activity."
            case .invalidStatus: "The activity JSON contains an unsupported status."
            case .missingPiResource: "The bundled Pi extension could not be found."
            case .invalidPiDestination: "A different file already occupies the Pi extension path."
            case .httpStatus(let status): "The activity endpoint returned HTTP \(status)."
            }
        }
    }
}
