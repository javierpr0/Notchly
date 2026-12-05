import Foundation

nonisolated enum TerminalLinkPolicy {
    private static let disallowedCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)

    static func url(from text: String) -> URL? {
        guard text.utf8.count <= 16 * 1024,
              !text.unicodeScalars.contains(where: { disallowedCharacters.contains($0) }),
              let decoded = text.removingPercentEncoding,
              !decoded.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let url = URL(string: text),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased() else { return nil }
        switch scheme {
        case "http", "https":
            guard let host = components.host, !host.isEmpty,
                  !host.unicodeScalars.contains(where: { disallowedCharacters.contains($0) }),
                  components.user == nil, components.password == nil,
                  components.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        case "mailto":
            // Older Foundation versions can escape a raw mailto fragment into
            // the recipient path before URLComponents sees it.
            guard !text.contains("#"), components.host == nil, !components.path.isEmpty,
                  components.path.contains("@"), !components.path.contains("#"),
                  !components.path.contains("/"), components.fragment == nil else { return nil }
        default:
            return nil
        }
        return url
    }

    static func localFileURL(from text: String) -> URL? {
        guard let url = URL(string: text), url.isFileURL,
              url.host == nil || url.host == "" || url.host?.lowercased() == "localhost",
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        return URL(fileURLWithPath: url.path)
    }
}

nonisolated struct TerminalLinkActivation {
    let commandPressed: Bool
    let isMouseClick: Bool
    let sameWindow: Bool
    let liveTerminal: Bool

    var allowsOpening: Bool { commandPressed && isMouseClick && sameWindow && liveTerminal }
}
