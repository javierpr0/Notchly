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

    var supportsModelSelection: Bool {
        [.claude, .codex, .openCode, .hermes, .gemini].contains(self)
    }

    var reasoningEfforts: [String] {
        switch self {
        case .claude: return ["low", "medium", "high", "xhigh", "max"]
        case .codex: return ["low", "medium", "high", "xhigh"]
        case .hermes: return ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
        default: return []
        }
    }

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
                if script.hasSuffix("/@google/gemini-cli/dist/index.js") || script.hasSuffix("/@google/gemini-cli/bundle/gemini.js") { return .gemini }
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

nonisolated struct AgentModelPreference: Codable, Equatable, Sendable {
    static let defaultsKey = "agentModelPreferences"
    var model = ""
    var effort = ""

    static func validModelID(_ id: String) -> Bool {
        func alphanumeric(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        }
        let bytes = id.utf8
        guard (1...128).contains(bytes.count), let first = bytes.first, alphanumeric(first) else { return false }
        return bytes.allSatisfy { alphanumeric($0) || [46, 95, 58, 47, 43, 45].contains($0) }
    }

    func arguments(for provider: AgentProvider) -> [String]? {
        var result: [String] = []
        if !model.isEmpty {
            guard provider.supportsModelSelection, Self.validModelID(model) else { return nil }
            if provider == .openCode {
                let parts = model.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
            }
            result += ["--model", model]
        }
        if !effort.isEmpty {
            guard provider.reasoningEfforts.contains(effort) else { return nil }
            switch provider {
            case .claude: result += ["--effort", effort]
            case .codex: result += ["-c", "model_reasoning_effort=" + effort]
            case .hermes: result += ["--reasoning", effort]
            default: return nil
            }
        }
        return result
    }

    static func parse(_ arguments: [String], for provider: AgentProvider) -> Self? {
        var preference = Self()
        var remaining = ArraySlice(arguments)
        if remaining.first == "--model" {
            remaining = remaining.dropFirst()
            guard let model = remaining.first, !model.isEmpty else { return nil }
            preference.model = model
            remaining = remaining.dropFirst()
        }
        if !remaining.isEmpty {
            guard remaining.count == 2, let flag = remaining.first, let value = remaining.last else { return nil }
            switch provider {
            case .claude where flag == "--effort": preference.effort = value
            case .hermes where flag == "--reasoning": preference.effort = value
            case .codex where flag == "-c" && value.hasPrefix("model_reasoning_effort="):
                preference.effort = String(value.dropFirst("model_reasoning_effort=".count))
            default: return nil
            }
            guard !preference.effort.isEmpty else { return nil }
        }
        guard preference.arguments(for: provider) == arguments else { return nil }
        return preference
    }

    static func load(from data: Data?) -> [AgentProvider: Self] {
        guard let data, data.count <= 16_384,
              let decoded = try? JSONDecoder().decode([AgentProvider: Self].self, from: data) else { return [:] }
        return decoded.filter { $0.value.arguments(for: $0.key) != nil }
    }

    static func encode(_ preferences: [AgentProvider: Self]) -> Data {
        (try? JSONEncoder().encode(preferences.filter { $0.value.arguments(for: $0.key) != nil })) ?? Data()
    }

    func command(_ base: String, for provider: AgentProvider, resuming: Bool) -> String? {
        if resuming { return base }
        guard let arguments = arguments(for: provider) else { return nil }
        return ([base] + arguments).joined(separator: " ")
    }
}

nonisolated struct AgentModelCatalogEntry: Equatable, Sendable {
    let id: String
    let efforts: [String]?
}

nonisolated enum AgentModelCatalog {
    static func read(provider: AgentProvider, home: URL, codexHome: URL? = nil) -> [AgentModelCatalogEntry] {
        let source: URL
        switch provider {
        case .claude: source = home.appendingPathComponent(".claude.json")
        case .codex: source = (codexHome ?? home.appendingPathComponent(".codex")).appendingPathComponent("models_cache.json")
        default: return []
        }
        guard let data = try? BoundedFileIO.read(at: source, maxBytes: 4 * 1024 * 1024) else { return [] }
        return parse(data, provider: provider)
    }

    static func parse(_ data: Data, provider: AgentProvider) -> [AgentModelCatalogEntry] {
        guard data.count <= 4 * 1024 * 1024,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        var entries: [String: AgentModelCatalogEntry] = [:]
        if provider == .codex {
            for row in (root["models"] as? [[String: Any]] ?? []).prefix(256) {
                guard let id = row["slug"] as? String, AgentModelPreference.validModelID(id),
                      row["visibility"] == nil || row["visibility"] as? String == "list" else { continue }
                let levels = (row["supported_reasoning_levels"] as? [[String: Any]])?
                    .compactMap { $0["effort"] as? String }
                    .filter { provider.reasoningEfforts.contains($0) }
                entries[id] = AgentModelCatalogEntry(id: id, efforts: levels)
            }
        } else if provider == .claude {
            func collect(_ ids: [String]) {
                for raw in ids.prefix(256) {
                    let id = raw.split(separator: "[", maxSplits: 1).first.map(String.init) ?? raw
                    guard id.hasPrefix("claude-"), AgentModelPreference.validModelID(id), entries.count < 256 else { continue }
                    entries[id] = AgentModelCatalogEntry(id: id, efforts: nil)
                }
            }
            if let offers = root["autoCompactOffer"] as? [String: [String: Any]] {
                for offer in offers.values.prefix(256) { collect(Array(offer.keys)) }
            }
            if let projects = root["projects"] as? [String: [String: Any]] {
                for project in projects.values.prefix(256) {
                    if let usage = project["lastModelUsage"] as? [String: Any] { collect(Array(usage.keys)) }
                }
            }
        }
        return entries.values.sorted { $0.id < $1.id }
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

nonisolated struct ExternalConversationID: Codable, Hashable, Sendable {
    let provider: AgentProvider
    let sessionID: String

    static func valid(_ value: String) -> Bool {
        let bytes = value.utf8
        func alphanumeric(_ b: UInt8) -> Bool {
            (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b)
        }
        return (1...128).contains(bytes.count) && bytes.first.map(alphanumeric) == true &&
            bytes.allSatisfy { alphanumeric($0) || $0 == 45 || $0 == 95 }
    }

    var resumeArguments: [String]? {
        guard isValid else { return nil }
        switch provider {
        case .claude, .hermes: return ["--resume", sessionID]
        case .codex: return ["resume", sessionID]
        case .openCode: return ["--session", sessionID]
        default: return nil
        }
    }

    var isValid: Bool {
        [.claude, .codex, .openCode, .hermes].contains(provider) && Self.valid(sessionID)
    }
}

nonisolated struct ExternalConversationReference: Codable, Equatable, Sendable {
    let id: ExternalConversationID
    let directory: String
    let storageRoot: String

    var isValid: Bool {
        id.isValid && [directory, storageRoot].allSatisfy {
            $0.hasPrefix("/") && $0.utf8.count <= 4096 &&
            !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }
    }

    func sameConversation(as other: Self) -> Bool {
        id == other.id && storageRoot == other.storageRoot
    }

    var storageEnvironment: [String: String] {
        guard isValid else { return [:] }
        switch id.provider {
        case .claude: return ["CLAUDE_CONFIG_DIR": storageRoot]
        case .codex: return ["CODEX_HOME": storageRoot]
        case .openCode: return ["XDG_DATA_HOME": storageRoot]
        case .hermes: return ["HERMES_HOME": storageRoot]
        default: return [:]
        }
    }
}
