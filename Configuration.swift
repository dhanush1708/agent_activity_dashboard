import Foundation

struct WindowsConfiguration: Sendable {
    static let current = WindowsConfiguration(info: Bundle.main.infoDictionary ?? [:])

    let host: String
    let user: String?
    let hostKeyAlias: String
    let dashboardPath: String?
    let activityURL: URL

    init?(info: [String: Any]) {
        func value(_ key: String) -> String? {
            guard let text = info[key] as? String, !text.isEmpty else { return nil }
            return text
        }

        let hostname = #"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?"#
        guard let host = value("WindowsHost"), host.utf8.count <= 253,
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                  $0.range(of: "^\(hostname)\\z", options: .regularExpression) != nil
              }) else { return nil }
        var url = URLComponents()
        url.scheme = "http"
        url.host = host
        url.port = 47864
        url.path = "/api/activity"
        guard let activityURL = url.url else { return nil }

        let invalidSSHCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            .union(CharacterSet(charactersIn: "\""))
        func sshValue(_ text: String) -> String? {
            text.rangeOfCharacter(from: invalidSSHCharacters) == nil ? text : nil
        }
        let alias = value("WindowsHostKeyAlias") ?? host
        self.host = host
        self.user = sshValue(alias).flatMap { _ in value("WindowsUser").flatMap(sshValue) }
        self.hostKeyAlias = alias
        self.dashboardPath = value("WindowsDashboardPath").flatMap { path in
            let invalidPathCharacters = CharacterSet.controlCharacters
                .union(CharacterSet(charactersIn: #"\:<>|?*""#))
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard path.rangeOfCharacter(from: invalidPathCharacters) == nil,
                  components.allSatisfy({ !$0.isEmpty && !$0.hasSuffix(".") && !$0.hasSuffix(" ") })
            else { return nil }
            return path
        }
        self.activityURL = activityURL
    }
}
