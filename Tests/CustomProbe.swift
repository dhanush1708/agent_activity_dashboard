import Foundation

@main
enum CustomProbe {
    static func main() async throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }

        try validateLocations()
        try await exerciseFile(in: directory)
        try exercisePi(in: directory)
        try exerciseInstaller(in: directory)
        print("Custom reader fixtures passed.")
    }

    private static func validateLocations() throws {
        try CustomReader.validate(CustomSource(location: "~/activity.json"))
        precondition((try? CustomReader.validate(CustomSource(location: "relative/activity.json"))) == nil)
        for location in ["https://example.com/api/activity", "HTTPS://[::1]:8443/activity"] {
            try CustomReader.validate(CustomSource(kind: .https, location: location))
        }
        for location in ["http://example.com/api/activity", "https:///activity", "https://example.com:70000/activity",
                         "https://user:password@example.com/activity", "https://@example.com/activity",
                         "https://%2F/activity", "https://%40example.com/activity", "https://%20/activity",
                         "https://example.com/activity?key=value", "https://example.com/activity?",
                         "https://example.com/activity#fragment", "https://example.com/activity#"] {
            precondition((try? CustomReader.validate(CustomSource(kind: .https, location: location))) == nil)
        }
        try CustomReader.validate(CustomSource(kind: .pi))
    }

    private static func exerciseFile(in directory: URL) async throws {
        let file = directory.appendingPathComponent("activity.json")
        try sample(stamp: "2026-12-09T03:27:41.000Z").write(to: file)

        var source = CustomSource(harness: "Example CLI", location: file.path)
        let original = source
        let snapshot = try await CustomReader.snapshot(source)
        precondition(snapshot.updated.timeIntervalSince1970 == 1_796_786_861)
        precondition(snapshot.chats.count == 1)
        let chat = snapshot.chats[0]
        precondition(chat.harness.rawValue == source.harness)
        precondition(chat.title == "Example turn")
        precondition(chat.agents.map(\.working) == [true, false])
        precondition(chat.agents.map(\.model) == ["example-model", "Unknown"])
        precondition(chat.agents.map(\.usage) == [["\(1_234.formatted()) tokens this turn"], ["0 tokens this turn"]])
        source.id = UUID()
        let other = try await CustomReader.read(source)
        precondition(chat.id != other[0].id)
        let again = try await CustomReader.read(original)
        precondition(chat.id == again[0].id)

        try Data(#"{"updatedAt":"2026-12-09T03:27:41Z","chats":[]}"#.utf8).write(to: file)
        let empty = try await CustomReader.read(source)
        precondition(empty.isEmpty)

        for unsupported in [#"{"messages":[]}"#, #"{"updatedAt":"2026-12-09T03:27:41Z","chats":[{}]}"#,
                            #"{"updatedAt":"2026-12-09T03:27:41Z","chats":[{"status":"workng"}]}"#,
                            #"{"updatedAt":"never","chats":[]}"#] {
            try Data(unsupported.utf8).write(to: file)
            let chats = try? await CustomReader.read(source)
            precondition(chats == nil)
        }
    }

    private static func exercisePi(in directory: URL) throws {
        let activity = directory.appendingPathComponent("agent-activity", isDirectory: true)
        let source = CustomSource(harness: "Pi", kind: .pi)
        let now = Date(timeIntervalSince1970: 1_796_786_861)
        let missing = try CustomReader.readPi(source, in: activity, now: now)
        precondition(missing.isEmpty)
        try FileManager.default.createDirectory(at: activity, withIntermediateDirectories: false)

        let fresh = sample(stamp: "2026-12-09T03:27:41Z")
        let stale = sample(stamp: "2026-12-09T03:27:10Z")
        try write(fresh, to: activity.appendingPathComponent("100.json"), modified: now)
        try write(fresh, to: activity.appendingPathComponent("101.json"), modified: now)
        try write(fresh, to: activity.appendingPathComponent("102.json"), modified: now.addingTimeInterval(-31))
        try write(stale, to: activity.appendingPathComponent("103.json"), modified: now)
        try write(Data("malformed".utf8), to: activity.appendingPathComponent("104.json"), modified: now)
        try write(fresh, to: activity.appendingPathComponent("105.tmp"), modified: now)
        let chats = try CustomReader.readPi(source, in: activity, now: now)
        precondition(chats.count == 2 && chats.allSatisfy { $0.harness.rawValue == "Pi" })
        precondition(chats[0].id != chats[1].id)
        let expired = try CustomReader.readPi(source, in: activity, now: now.addingTimeInterval(31))
        precondition(expired.isEmpty)
    }

    private static func exerciseInstaller(in directory: URL) throws {
        let resource = directory.appendingPathComponent("bundled.ts")
        let extensions = directory.appendingPathComponent("extensions", isDirectory: true)
        let installed = extensions.appendingPathComponent("agent-activity.ts")
        let bundledExtension = Data("export default function () {}".utf8)
        try bundledExtension.write(to: resource)
        try CustomReader.installPi(from: resource, in: extensions)
        let copied = try Data(contentsOf: installed)
        precondition(copied == bundledExtension)
        try CustomReader.installPi(from: resource, in: extensions)

        let existingExtension = Data("existing custom extension".utf8)
        try existingExtension.write(to: installed)
        precondition((try? CustomReader.installPi(from: resource, in: extensions)) == nil)
        let preserved = try Data(contentsOf: installed)
        precondition(preserved == existingExtension)
    }

    private static func write(_ data: Data, to file: URL, modified: Date) throws {
        try data.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
    }

    private static func sample(stamp: String) -> Data {
        Data("""
        {
          "updatedAt": "\(stamp)",
          "chats": [
            {
              "id": "example", "title": "Example turn", "status": "working", "model": "example-model", "tokens": 1234,
              "agents": [{"id": "waiter", "name": "Waiting agent", "status": "waiting", "tokens": 0}]
            },
            {"id": "finished", "title": "Completed turn", "status": "idle"}
          ]
        }
        """.utf8)
    }
}
