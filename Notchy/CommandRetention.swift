import Foundation

nonisolated enum CommandRetention {
    static let maxCommands = 500
    static let maxCommandBytes = 16 * 1024
    static let maxFileBytes = 32 * 1024 * 1024
    static let maxHistoryBytes = 2 * 1024 * 1024

    static func accepts(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && text.utf8.count <= maxCommandBytes && ShellSafety.sanitizePastedText(text) == text
    }

    static func trim(_ commands: [StoredCommand]) -> [StoredCommand] {
        commands.count > maxCommands ? orderedUnique(commands) : commands
    }

    static func limit(_ commands: [StoredCommand]) -> [StoredCommand] {
        orderedUnique(commands.filter { accepts($0.text) })
    }

    private static func orderedUnique(_ commands: [StoredCommand]) -> [StoredCommand] {
        var seen = Set<String>()
        return commands.enumerated().sorted {
            if $0.element.count != $1.element.count { return $0.element.count > $1.element.count }
            if $0.element.lastUsed != $1.element.lastUsed { return $0.element.lastUsed > $1.element.lastUsed }
            return $0.offset < $1.offset
        }.compactMap {
            guard seen.count < maxCommands, seen.insert($0.element.text).inserted else { return nil }
            return StoredCommand(text: $0.element.text, count: max(1, $0.element.count), lastUsed: $0.element.lastUsed)
        }
    }

    static func history(_ data: Data) -> [StoredCommand] {
        var result: [StoredCommand] = []
        var seen = Set<String>()
        for line in data.split(separator: 10).reversed() {
            guard var text = String(data: Data(line), encoding: .utf8) else { continue }
            var date = Date.distantPast.addingTimeInterval(Double(maxCommands - result.count))
            if text.hasPrefix(": "), let separator = text.firstIndex(of: ";") {
                let timestamp = text.dropFirst(2).prefix(while: { $0 != ":" })
                if let seconds = TimeInterval(timestamp), seconds.isFinite { date = Date(timeIntervalSince1970: seconds) }
                text = String(text[text.index(after: separator)...])
            }
            text = text.trimmingCharacters(in: .whitespaces)
            guard text.count >= 2, !["ls", "cd", "pwd", "clear", "exit"].contains(text),
                  accepts(text), seen.insert(text).inserted else { continue }
            result.append(StoredCommand(text: text, count: 1, lastUsed: date))
            if result.count == maxCommands { break }
        }
        return result
    }
}
