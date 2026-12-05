import Foundation

/// Turns the tail of the terminal buffer into a `TerminalStatus`.
///
/// This heuristic keys off Claude Code's on-screen copy (spinner glyphs, the
/// token-counter line, "Esc to cancel"), which makes it the most fragile
/// surface in the app: a wording change upstream silently breaks every
/// notification, the notch pill and idle-sleep prevention. Kept free of
/// AppKit/SwiftTerm so it can be driven directly from tests with canned rows.
enum TerminalStatusClassifier {

    /// Claude draws this rule between its output and the prompt box. Everything
    /// above it is "what Claude said"; the box below is chrome.
    static let separator = "\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}"

    private static let spinnerCharacters: Set<Character> = ["·", "✢", "✳", "✶", "✻", "✽"]

    /// opencode's TUI animates its busy indicator with these braille frames
    /// (`packages/tui/src/component/spinner.tsx`). Unlike Claude's spinner
    /// glyphs they are plain braille, so a bare frame is not enough: the text
    /// after it must match a known opencode label.
    private static let openCodeSpinnerFrames: Set<Character> = [
        "\u{280B}", "\u{2819}", "\u{2839}", "\u{2838}", "\u{283C}",
        "\u{2834}", "\u{2826}", "\u{2827}", "\u{2807}", "\u{280F}"
    ]
    /// Labels the TUI renders right after the spinner while a turn or tool
    /// runs ("Thinking", "Thinking: <task>", and the tool display titles from
    /// `routes/session/permission.tsx` / `session/index.tsx`).
    private static let openCodeSpinnerLabels: [String] = [
        "Thinking",
        "Shell command",
        "Edit ",
        "Read ",
        "Glob \"",
        "Grep \"",
        "List ",
        "Task",
        "WebFetch ",
        "Access external directory",
        "Call tool "
    ]
    private static let errorPatterns: [String] = ["error:", "failed", "permission denied"]
    private static let errorSymbols: Set<Character> = ["\u{2717}", "\u{2718}"]

    /// detectError only ever needs to look at the bottom of the scanned tail.
    static let errorScanRows = 25

    struct Reading: Equatable {
        var status: TerminalStatus
        /// Last visible line, sanitized — used as the notification body.
        /// Only computed for `.idle`, since that is the only state that can
        /// promote to `.taskCompleted`.
        var summary: String?
        var hadError: Bool
    }

    /// Single entry point used by the terminal view: one pass over the tail
    /// rows produces the status plus everything the notification needs.
    static func evaluate(tailLines: [String]) -> Reading {
        let (visible, full) = texts(fromTail: tailLines)
        let status = classify(visibleText: visible, fullText: full)
        guard status == .idle else {
            return Reading(status: status, summary: nil, hadError: false)
        }
        return Reading(
            status: status,
            summary: extractSummary(from: visible),
            hadError: detectError(in: tailLines.suffix(errorScanRows))
        )
    }

    static func evaluate(tailLines: [String], owner: TerminalOwner, previous: TerminalStatus) -> Reading {
        let status: TerminalStatus
        switch owner {
        case .unknown:
            status = .unknown
        case .stopped, .shell, .other:
            return Reading(status: .idle, summary: nil, hadError: false)
        case .agent(let provider, _):
            let lines = tailLines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            switch provider {
            case .claude, .codex:
                status = classifyComposer(lines, provider: provider, previous: previous)
            case .openCode:
                status = classifyOpenCode(lines, previous: previous)
            case .hermes:
                status = classifyHermes(lines, previous: previous)
            case .gemini:
                status = classifyGemini(lines, previous: previous)
            case .kiro, .grok:
                status = classifyGeneric(lines, previous: previous)
            }
        }
        guard status == .idle else { return Reading(status: status, summary: nil, hadError: false) }
        let (visible, _) = texts(fromTail: tailLines)
        return Reading(status: status, summary: extractSummary(from: visible),
                       hadError: detectError(in: tailLines.suffix(errorScanRows)))
    }

    private static var expressionCache: [String: NSRegularExpression] = [:]

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        let expression: NSRegularExpression
        if let cached = expressionCache[pattern] {
            expression = cached
        } else {
            guard let compiled = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return false }
            expressionCache[pattern] = compiled
            expression = compiled
        }
        return expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    // Provider-specific screen adapters follow the Kestro classifier (MIT).
    // A redraw without the current composer does not prove a turn ended.
    private static func classifyComposer(_ lines: [String], provider: AgentProvider, previous: TerminalStatus) -> TerminalStatus {
        let composer = lines.lastIndex {
            matches($0, #"^[›❯>](?:\s|$)"#) && !matches($0, #"^[›❯>]\s*\d+\."#)
        }
        let footer = composer.map { Array(lines.dropFirst($0 + 1)) } ?? lines
        let controls = footer.joined(separator: "\n")
        if footer.contains(where: {
            matches($0, #"^(?:enter to (?:confirm|select).*?[·|]\s*)?esc to cancel[. ]*$"#)
                || matches($0, #"^press enter to confirm or esc to cancel$"#)
                || matches($0, #"enter to submit answers?\s*\|\s*esc to interrupt$"#)
        }) { return .waitingForInput }
        let options = footer.contains { matches($0, #"^[›❯]\s*\d+\."#) }
        if options && ["do you want to proceed", "do you want to make this edit", "allow this tool", "permission required"].contains(where: {
            controls.lowercased().contains($0)
        }) { return .waitingForInput }

        let output = (composer.map { Array(lines.prefix($0)) } ?? lines).filter { !$0.contains(separator) }
        let lastOutput = output.last ?? ""
        if provider == .claude {
            if hasTokenCounterLine(lastOutput)
                || matches(lastOutput, #"^[·✢✳✶✻✽*] Waiting for [0-9]+ background agents? to finish\b"#) {
                return .working
            }
        } else if hasOpenCodeSpinnerLine(lastOutput)
            || matches(lastOutput, #"^• .+\besc to interrupt\)?(?:\s+·\s.*)?$"#) {
            return .working
        }
        if footer.contains(where: { matches($0, #"^\(?esc to interrupt\b"#) }) { return .working }
        if matches(lastOutput, #"^(?:[●⎿]\s*)?interrupted by user|^[·•] interrupted"#) { return .interrupted }
        return composer == nil ? previous : .idle
    }

    private static func classifyOpenCode(_ lines: [String], previous: TerminalStatus) -> TerminalStatus {
        for index in lines.indices.reversed() {
            let line = lines[index].lowercased()
            if hasOpenCodeQuestionFooter(line) || line == "permission required" || line == "┃ permission required"
                || matches(line, #"⇆\s+select\s+enter\s+confirm"#) {
                return .waitingForInput
            }
            if matches(line, #"\besc\s+(?:(?:again\s+)?to\s+)?interrupt\b"#)
                || (index >= lines.count - 3 && matches(line, #"[■⬝▰▱]{4,}"#)) {
                return .working
            }
            let next = index + 1 < lines.count ? lines[index + 1].lowercased() : ""
            if matches(line + " " + next, #"ctrl\+p\b.*\bcommands\b"#)
                || line.contains("esc exit shell mode") {
                return .idle
            }
        }
        if lines.joined(separator: "\n").contains("Allow once") && lines.joined(separator: "\n").contains("Reject") {
            return .waitingForInput
        }
        if hasOpenCodeSpinnerLine(lines.joined(separator: "\n")) { return .working }
        if lines.contains(where: { $0.hasPrefix("Ask anything") }) {
            return lines.contains(where: { $0.contains("· interrupted") }) ? .interrupted : .idle
        }
        return previous
    }

    private static func classifyHermes(_ lines: [String], previous: TerminalStatus) -> TerminalStatus {
        let footer = lines.suffix(6)
        for line in footer.reversed() {
            if matches(line, #"^☤\s+❯(?:\s|$)"#) { return .working }
            if matches(line, #"^[⚠?✎]\s+❯(?:\s|$)"#) { return .waitingForInput }
            if matches(line, #"^(?:\S+\s+)?❯(?:\s|$)(?!\s*(?:allow|deny|add to|show full|\d+\.))"#) {
                return .idle
            }
        }
        let modal = lines.suffix(20).joined(separator: "\n")
        if matches(modal, #"\bdangerous command\b"#) && matches(modal, #"\ballow once\b[\s\S]*\bdeny\b"#) {
            return .waitingForInput
        }
        if footer.contains(where: { matches($0, #"type 1/2/3,? or use ↑/↓ then enter|type your answer here and press enter"#) }) {
            return .waitingForInput
        }
        if footer.contains(where: { matches($0, #"msg=interr(?:upt|umpir)\b.* /queue\b.* /steer\b"#) }) { return .working }
        return previous
    }

    private static func classifyGemini(_ lines: [String], previous: TerminalStatus) -> TerminalStatus {
        // Gemini 0.68.0's LoadingIndicator uses "esc to cancel, <timer>"
        // for active streaming, unlike a permission dialog's cancel control.
        let footer = lines.suffix(12)
        for line in footer.reversed() {
            if line.contains("Waiting for user confirmation") ||
                matches(line, #"press enter to submit, esc to cancel"#) { return .waitingForInput }
            if matches(line, #"\(esc to cancel,\s*[0-9].*\)"#) { return .working }
        }
        let joined = footer.joined(separator: "\n").lowercased()
        if joined.contains("allow once") && (joined.contains("deny") || joined.contains("cancel") || joined.contains("reject")) {
            return .waitingForInput
        }
        if footer.contains(where: { $0.contains("Type your message or @path/to/file") }) { return .idle }
        return classifyGeneric(lines, previous: previous)
    }

    private static func classifyGeneric(_ lines: [String], previous: TerminalStatus) -> TerminalStatus {
        // Kiro and Grok use the shared Kestro TUI heuristics. A known current
        // composer is required to promote an incomplete repaint to idle.
        let composer = lines.lastIndex { matches($0, #"^[›❯>](?:\s|$)"#) && !matches($0, #"^[›❯>]\s*\d+\."#) }
        let footer = composer.map { Array(lines.dropFirst($0 + 1)) } ?? Array(lines.suffix(8))
        let controls = footer.joined(separator: "\n").lowercased()
        if ["permission required", "do you want to proceed", "do you want to make this edit", "allow this tool"].contains(where: {
            controls.contains($0)
        }) || footer.contains(where: { matches($0, #"^(?:.*[·|]\s*)?esc to cancel$"#) }) { return .waitingForInput }
        if footer.contains(where: { matches($0, #"^\(?esc to interrupt\b"#) }) { return .working }
        let output = (composer.map { Array(lines.prefix($0)) } ?? lines).filter { !$0.contains(separator) }
        let last = output.last ?? ""
        if hasTokenCounterLine(last) || hasOpenCodeSpinnerLine(last) { return .working }
        if matches(last, #"^(?:interrupted by user|[·•] interrupted)"#) { return .interrupted }
        return composer == nil ? previous : .idle
    }

    /// Splits the scanned tail into the text above the prompt separator
    /// (`visible`) and the whole tail (`full`). "Esc to cancel" and
    /// "esc to interrupt" live inside the prompt box, below the separator,
    /// so they are only ever found in `full`.
    static func texts(fromTail tailLines: [String]) -> (visible: String, full: String) {
        let aboveSeparator: [String]
        if let idx = tailLines.lastIndex(where: { $0.contains(separator) }) {
            aboveSeparator = Array(tailLines.prefix(idx))
        } else {
            aboveSeparator = tailLines
        }
        return (relevantText(from: aboveSeparator), relevantText(from: tailLines))
    }

    /// Last 20 non-blank lines, joined by newlines.
    static func relevantText(from lines: [String]) -> String {
        let nonBlankLines = lines.filter { !$0.allSatisfy({ $0 == " " }) }
        return nonBlankLines.suffix(20).joined(separator: "\n")
    }

    static func classify(visibleText: String, fullText: String) -> TerminalStatus {
        let controls = fullText.components(separatedBy: "\n").map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        let lastRule = controls.lastIndex { $0.contains(separator) }
        let footer = lastRule.map { Array(controls.dropFirst($0 + 1)) } ?? controls
        // A permission prompt can coexist with a frozen spinner.
        if footer.contains(where: {
            $0 == "esc to cancel" || $0.hasSuffix(" · esc to cancel") || $0.hasSuffix(" | esc to cancel")
        }) {
            return .waitingForInput
        }
        if footer.contains(where: { $0 == "permission required" || $0 == "┃ permission required" })
            || (footer.joined(separator: "\n").contains("allow once") && footer.joined(separator: "\n").contains("reject"))
            || hasOpenCodeQuestionFooter(footer.joined(separator: "\n")) {
            return .waitingForInput
        }
        if hasTokenCounterLine(visibleText) || footer.contains(where: {
            $0 == "(esc to interrupt)" || $0.hasPrefix("esc to interrupt")
        }) {
            return .working
        }
        // Adapted from Kestro's terminal status classifier (MIT): only a
        // current status line, not an earlier transcript, can signal this wait.
        if let last = visibleText.split(separator: "\n").last,
           let first = last.first, spinnerCharacters.contains(first),
           last.dropFirst().range(of: #"^ Waiting for [0-9]+ background agents? to finish\b"#, options: .regularExpression) != nil {
            return .working
        }
        if hasOpenCodeSpinnerLine(visibleText) {
            return .working
        }
        if visibleText.contains("Interrupted") || visibleText.contains("· interrupted") {
            return .interrupted
        }
        return .idle
    }

    /// A Claude status line looks like `✻ Thinking… (12s · ↑ 1.2k tokens)`:
    /// spinner glyph, space, and an ellipsis somewhere after it.
    static func hasTokenCounterLine(_ text: String) -> Bool {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.contains { line in
            guard let first = line.first, spinnerCharacters.contains(first) else { return false }
            guard line.dropFirst().first == " " else { return false }
            return line.contains("…")
        }
    }

    /// An opencode busy line looks like `⠹ Thinking` or `⠸ Edit src/foo.ts`:
    /// braille frame, space, then one of the labels its TUI uses while a turn
    /// or tool is running. The label check keeps static braille content in
    /// scrollback (READMEs, dotfiles) from reading as eternal activity.
    static func hasOpenCodeSpinnerLine(_ text: String) -> Bool {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.contains { line in
            guard let first = line.first, openCodeSpinnerFrames.contains(first) else { return false }
            guard line.dropFirst().first == " " else { return false }
            let rest = String(line.dropFirst(2))
            return openCodeSpinnerLabels.contains { rest.hasPrefix($0) }
        }
    }

    /// opencode's question dialog paints a key-hint footer with fixed copy:
    /// `esc dismiss` plus `↑↓ select` / `enter submit` / `enter toggle` /
    /// `enter confirm`, depending on the question shape. Requiring both parts
    /// keeps stray output containing just one of the words idle.
    static func hasOpenCodeQuestionFooter(_ text: String) -> Bool {
        guard text.contains("esc dismiss") else { return false }
        return text.contains("↑↓ select")
            || text.contains("enter submit")
            || text.contains("enter toggle")
            || text.contains("enter confirm")
    }

    static func extractSummary(from text: String) -> String? {
        var lines = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix(separator) }
        // opencode's idle editor paints a rotating "Ask anything…" tip at the
        // prompt; everything from there down is chrome, not the answer. The
        // summary is the agent's last output above it.
        if let promptStart = lines.firstIndex(where: { $0.contains("Ask anything") }) {
            lines = Array(lines.prefix(promptStart))
        }
        guard let last = lines.last else { return nil }
        // Notifications display whatever appeared on the last visible line,
        // which is attacker-controllable (any program in the terminal can emit
        // bidi overrides / control chars / arbitrary unicode). Strip control
        // and bidi characters before letting the text leave the app.
        return ShellSafety.sanitizeForDisplay(String(last.prefix(100)))
    }

    static func detectError<S: Sequence>(in lines: S) -> Bool where S.Element == String {
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let lower = trimmed.lowercased()
            for pattern in errorPatterns where lower.contains(pattern) { return true }
            if let first = trimmed.first, errorSymbols.contains(first) { return true }
        }
        return false
    }

}
