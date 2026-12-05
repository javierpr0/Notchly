import Foundation

nonisolated struct AutocompleteSuggestion: Equatable {
    let command: String
    let score: Double
}

/// Ranks stored commands against what the user has typed. Split out from
/// `AutocompleteEngine` so the scoring can be exercised with a fixed command
/// list and a fixed `now`, without touching CommandStore's disk-backed cache.
nonisolated final class AutocompleteRanker {
    let maxSuggestions: Int

    init(maxSuggestions: Int = 7) {
        self.maxSuggestions = maxSuggestions
    }

    static let maxCachedCommands = 2_048
    static let maxCacheBytes = 2 * 1024 * 1024
    private(set) var cachedBytes = 0
    private var lowercasedCache: [String: String] = [:]
    var cachedCommandCount: Int { lowercasedCache.count }

    func clearCache() {
        lowercasedCache.removeAll()
        cachedBytes = 0
    }

    private func lowercased(_ source: String) -> String {
        if let cached = lowercasedCache[source] { return cached }
        let lower = source.lowercased()
        if source.utf8.count <= CommandRetention.maxCommandBytes {
            let cost = source.utf8.count + lower.utf8.count
            if lowercasedCache.count >= Self.maxCachedCommands || cachedBytes + cost > Self.maxCacheBytes {
                lowercasedCache.removeAll(keepingCapacity: true)
                cachedBytes = 0
            }
            cachedBytes += cost
            lowercasedCache[source] = lower
        }
        return lower
    }

    func rank(input: String, commands: [StoredCommand], now: Date = Date()) -> [AutocompleteSuggestion] {
        guard input.count >= 2, !commands.isEmpty else { return [] }

        let lowercasedInput = input.lowercased()
        var scored: [AutocompleteSuggestion] = []

        for cmd in commands {
            // Skip exact matches
            guard cmd.text != input else { continue }

            let lowercasedCmd = lowercased(cmd.text)
            var score: Double = 0

            if lowercasedCmd.hasPrefix(lowercasedInput) {
                // Exact prefix match — highest base score
                score = 100
            } else if Self.fuzzyMatch(query: lowercasedInput, target: lowercasedCmd) {
                // Fuzzy match — lower base score
                score = 40
            } else {
                continue
            }

            // Frequency bonus (log scale to avoid domination)
            score += min(log2(Double(cmd.count) + 1) * 5, 30)

            // Recency bonus
            let daysSinceUse = now.timeIntervalSince(cmd.lastUsed) / 86400
            if daysSinceUse < 1 {
                score += 20
            } else if daysSinceUse < 7 {
                score += 10
            } else if daysSinceUse < 30 {
                score += 5
            }

            // Shorter commands slightly preferred (less noise)
            score -= Double(cmd.text.count) * 0.1

            scored.append(AutocompleteSuggestion(command: cmd.text, score: score))
        }

        scored.sort { $0.score > $1.score }
        return Array(scored.prefix(maxSuggestions))
    }

    /// Subsequence match: every character of `query` appears in `target`, in
    /// order, not necessarily adjacent.
    static func fuzzyMatch(query: String, target: String) -> Bool {
        var queryIdx = query.startIndex
        var targetIdx = target.startIndex

        while queryIdx < query.endIndex && targetIdx < target.endIndex {
            if query[queryIdx] == target[targetIdx] {
                queryIdx = query.index(after: queryIdx)
            }
            targetIdx = target.index(after: targetIdx)
        }

        return queryIdx == query.endIndex
    }
}

nonisolated enum AutocompleteEditingPolicy {
    static func input(beforeCursor: String, afterCursor: String, shellIsForeground: Bool, alternateBuffer: Bool) -> String? {
        guard shellIsForeground, !alternateBuffer, afterCursor.trimmingCharacters(in: .whitespaces).isEmpty,
              beforeCursor.utf8.count <= CommandRetention.maxCommandBytes else { return nil }
        // The first prompt delimiter belongs to the shell, not redirections in the command.
        let markers: Set<Character> = ["$", "%", ">", "#", "❯", "➜", "λ"]
        for i in beforeCursor.indices where markers.contains(beforeCursor[i]) {
            let next = beforeCursor.index(after: i)
            guard next < beforeCursor.endIndex, beforeCursor[next] == " " else { continue }
            let input = String(beforeCursor[beforeCursor.index(after: next)...])
            return valid(input) ? input : nil
        }
        return nil
    }

    static func valid(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= CommandRetention.maxCommandBytes &&
        !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) &&
        ShellSafety.sanitizePastedText(value) == value
    }

    static func insertion(command: String, input: String, byWord: Bool) -> String? {
        guard valid(command), valid(input), command != input else { return nil }
        if command.hasPrefix(input) {
            let suffix = String(command.dropFirst(input.count))
            if !byWord { return suffix }
            let whitespace = suffix.prefix(while: \.isWhitespace)
            let remaining = suffix.dropFirst(whitespace.count)
            return String(whitespace) + String(remaining.prefix(while: { !$0.isWhitespace }))
        }
        // Fuzzy replacement is explicit and restricted to a predictable ASCII edit.
        guard !byWord, input.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
        return String(repeating: "\u{7f}", count: input.count) + command
    }
}
