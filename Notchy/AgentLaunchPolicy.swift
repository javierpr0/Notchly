import Foundation

nonisolated enum AgentProvider: String, CaseIterable, Codable, Sendable {
    case claude, codex, openCode, hermes, gemini, kiro, grok

    var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .openCode: return "OpenCode"
        case .hermes: return "Hermes"
        case .gemini: return "Gemini CLI"
        case .kiro: return "Kiro"
        case .grok: return "Grok Build"
        }
    }

    var executableName: String {
        switch self {
        case .openCode: return "opencode"
        case .kiro: return "kiro-cli"
        default: return rawValue
        }
    }

    var defaultArguments: [String] { self == .kiro ? ["chat"] : [] }

    var launchCommand: String { ([executableName] + defaultArguments).joined(separator: " ") }

    static func defaultLaunch(for command: String) -> Self? {
        let normalized = command.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return allCases.first { $0.launchCommand == normalized }
    }

    var supportsManagedQueue: Bool { self == .claude || self == .openCode }

    static func recognize(executable: String, arguments: [String] = []) -> Self? {
        let name = (executable as NSString).lastPathComponent.lowercased()
        if let provider = allCases.first(where: { $0.executableName == name }) { return provider }
        let path = (executable as NSString).pathComponents
        if path.count >= 3, path[path.count - 3] == "claude", path[path.count - 2] == "versions",
           name.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+(?:[-.][a-z0-9.]+)?$"#, options: .regularExpression) != nil {
            return .claude
        }
        if name == "claude-code" { return .claude }
        if name == "codex-cli" { return .codex }
        if name == "opencode-agent" { return .openCode }
        if name == "hermes-agent" { return .hermes }
        if name == "xai-grok-shell" { return .grok }
        if name.hasPrefix("codex-") && name.hasSuffix("-apple-darwin") { return .codex }
        if name == "grok-build" { return .grok }
        if name == "kiro-cli-chat" { return .kiro }
        let scriptInterpreter = ["node", "nodejs", "bun", "sh", "bash", "zsh"].contains(name)
            || name.hasPrefix("python")
        if scriptInterpreter {
            // Only a launcher script, never an unrelated command argument.
            if let script = arguments.dropFirst().first, !script.hasPrefix("-") {
                let basename = (script as NSString).lastPathComponent.lowercased()
                if script.hasSuffix("/@google/gemini-cli/dist/index.js") { return .gemini }
                if script.hasSuffix("/@openai/codex/bin/codex.js") { return .codex }
                return allCases.first(where: { $0.executableName == basename })
            }
        }
        if name.hasPrefix("python"),
           let codeIndex = arguments.firstIndex(of: "-c"),
           codeIndex > 0, codeIndex + 1 < arguments.count,
           arguments.dropFirst().prefix(codeIndex - 1).allSatisfy({ $0 == "-I" }),
           arguments[codeIndex + 1].contains("hermes_cli") {
            return .hermes
        }
        return nil
    }
}

nonisolated enum ProjectAgentPreference: Equatable, Sendable {
    static let defaultsKey = "preferredProjectAgent"
    case automatic
    case shell
    case provider(AgentProvider)

    init(storedValue: String?) {
        switch storedValue {
        case "shell": self = .shell
        case .some(let value):
            self = AgentProvider(rawValue: value).map(Self.provider) ?? .automatic
        case nil: self = .automatic
        }
    }

    func launchCommand(hasClaudeMd: Bool, hasAgentsMd: Bool) -> String? {
        switch self {
        case .automatic:
            return AgentLaunchPolicy.resolve(hasClaudeMd: hasClaudeMd, hasAgentsMd: hasAgentsMd).launchCommand
        case .shell: return nil
        case .provider(let provider): return provider.launchCommand
        }
    }
}

/// Decides which agent CLI a spawned terminal should auto-launch based on
/// the marker files present in the project directory. Pure so the launch
/// matrix is unit-testable; `TerminalManager` owns the filesystem probes.
nonisolated enum AgentLaunchPolicy: Equatable {
    case claude
    case openCode
    case none

    /// Claude keeps priority when both markers exist, matching the historical
    /// behaviour of projects that carry a CLAUDE.md.
    static func resolve(hasClaudeMd: Bool, hasAgentsMd: Bool) -> AgentLaunchPolicy {
        if hasClaudeMd { return .claude }
        if hasAgentsMd { return .openCode }
        return .none
    }

    /// The CLI appended after `cd <dir> && clear`; nil leaves a bare shell.
    var launchCommand: String? {
        switch self {
        case .claude: return "claude"
        case .openCode: return "opencode"
        case .none: return nil
        }
    }
}
