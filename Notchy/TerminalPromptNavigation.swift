import Foundation

nonisolated struct TerminalPromptTurn: Identifiable, Equatable, Sendable {
    let row: Int
    let title: String
    let snippet: String
    let signature: String
    var id: Int { row }
}

nonisolated struct TerminalPromptIndex: Sendable {
    let turns: [TerminalPromptTurn]
    let rowCount: Int
    let fingerprint: Int
}

nonisolated enum TerminalPromptNavigation {
    private static let prompt = try? NSRegularExpression(pattern: #"^\s*(?:[│┃|]\s*)?[>❯›]\s+(\S.*?)\s*(?:[│┃|])?\s*$"#)

    static func scan(_ data: Data, visibleRows: Int, cursorY: Int) -> TerminalPromptIndex {
        var all = data.split(separator: 10, omittingEmptySubsequences: false)
        if data.last == 10 { all.removeLast() }
        let count = all.count
        let liveRow = min(count, max(0, count - max(1, visibleRows)) + max(0, cursorY))
        let start = max(0, liveRow - 2_000)
        let rows = all[start..<liveRow].map { String(decoding: $0.prefix(2_048), as: UTF8.self) }
        var hits: [(row: Int, text: String, last: Int)] = []
        var i = 0
        while i < rows.count {
            let raw = rows[i]
            guard let prompt, let match = prompt.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
                  let range = Range(match.range(at: 1), in: raw) else { i += 1; continue }
            var text = clean(String(raw[range]))
            if text.isEmpty || ["Ask anything", "Type your message", "Type a message"].contains(where: { text.hasPrefix($0) }) {
                i += 1
                continue
            }
            let first = i
            let boxed = raw.trimmingCharacters(in: .whitespaces).first.map { "│┃|".contains($0) } == true
            if boxed {
                while i + 1 < rows.count && i - first < 4 {
                    let following = rows[i + 1].trimmingCharacters(in: .whitespaces)
                    guard let border = following.first, "│┃|".contains(border),
                          let last = following.last, "│┃|".contains(last), following.count > 2 else { break }
                    let inside = clean(String(following.dropFirst().dropLast()))
                    guard !inside.isEmpty, !inside.hasPrefix(">"), !inside.hasPrefix("❯"), !inside.hasPrefix("›") else { break }
                    text += " " + inside
                    i += 1
                }
            }
            hits.append((first, String(text.prefix(300)), i))
            i += 1
        }
        let turns = hits.enumerated().map { index, hit in
            let next = index + 1 < hits.count ? hits[index + 1].row : rows.count
            let end = min(next, hit.last + 5)
            let snippet = hit.last + 1 < end ? rows[(hit.last + 1)..<end].map(clean).filter { !$0.isEmpty }.joined(separator: " ") : ""
            return TerminalPromptTurn(row: start + hit.row, title: String(hit.text.prefix(90)),
                                      snippet: String(snippet.prefix(180)), signature: hit.text)
        }
        return TerminalPromptIndex(turns: turns, rowCount: count, fingerprint: data.hashValue)
    }

    static func target(_ turn: TerminalPromptTurn, originalFingerprint: Int, current: TerminalPromptIndex, visibleRows: Int) -> Int? {
        let matches = current.turns.filter { $0.signature == turn.signature && $0.snippet == turn.snippet }
        let destination: TerminalPromptTurn?
        if originalFingerprint == current.fingerprint {
            destination = matches.first { $0.row == turn.row }
        } else {
            destination = matches.count == 1 ? matches.first : nil
        }
        guard let destination else { return nil }
        return min(max(0, current.rowCount - max(1, visibleRows)), destination.row)
    }

    private static func clean(_ value: String) -> String {
        ShellSafety.sanitizeForDisplay(value).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
