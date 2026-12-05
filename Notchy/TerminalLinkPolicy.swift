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
        guard let url = URL(string: text), url.isFileURL, !url.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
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

nonisolated enum TerminalLinkRecognizer {
    static func token(rows: [String], row: Int, column: Int, columns: Int) -> String? {
        guard rows.indices.contains(row), column >= 0, column < columns else { return nil }
        func cells(_ index: Int) -> [Character] {
            Array(rows[index].prefix(columns)).map { $0 == "\0" ? " " : $0 }
        }
        let current = cells(row)
        guard current.indices.contains(column), !current[column].isWhitespace else { return nil }
        var start = column, end = column + 1
        while start > 0, !current[start - 1].isWhitespace { start -= 1 }
        while end < current.count, !current[end].isWhitespace { end += 1 }
        var token = String(current[start..<end])
        var index = row
        var boundary = start == 0 && !["http://", "https://", "file://", "/", "./", "~/"].contains(where: { token.hasPrefix($0) })
        while boundary, index > max(0, row - 2) {
            index -= 1
            let previous = cells(index)
            guard previous.count == columns, previous.last?.isWhitespace == false else { break }
            let suffix = previous.reversed().prefix { !$0.isWhitespace }.reversed()
            token = String(suffix) + token
            boundary = suffix.count == columns
        }
        index = row
        boundary = end == columns
        while boundary, index + 1 < rows.count, index < row + 2 {
            index += 1
            let next = cells(index)
            let prefix = next.prefix { !$0.isWhitespace }
            guard !prefix.isEmpty, !["http://", "https://", "file://"].contains(where: { String(prefix).hasPrefix($0) }) else { break }
            token += String(prefix)
            boundary = prefix.count == columns
        }
        guard token.utf8.count <= 16 * 1024 else { return nil }
        return token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'()[],;"))
    }

    static func webURL(_ token: String) -> URL? {
        let lower = token.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return TerminalLinkPolicy.url(from: token)
        }
        if lower.hasPrefix("www."), lower.dropFirst(4).contains(".") {
            return TerminalLinkPolicy.url(from: "https://" + token)
        }
        if token.range(of: #"^(?:localhost|127\.0\.0\.1|0\.0\.0\.0)(?::[0-9]+)?(?:/.*)?$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return TerminalLinkPolicy.url(from: "http://" + token)
        }
        return nil
    }

    static func isClick(distance: Double, elapsed: TimeInterval, clickCount: Int, selectedText: Bool) -> Bool {
        distance >= 0 && distance <= 3 && elapsed >= 0 && elapsed < 1 && clickCount == 1 && !selectedText
    }
}
