import XCTest

final class AgentLaunchPolicyTests: XCTestCase {
    func testProviderCatalogRecognizesExecutableNamesAndKiroArguments() {
        for provider in AgentProvider.allCases {
            XCTAssertEqual(AgentProvider.recognize(executable: "/fixture/bin/" + provider.executableName), provider)
        }
        XCTAssertEqual(AgentProvider.kiro.defaultArguments, ["chat"])
        XCTAssertEqual(AgentProvider.codex.defaultArguments, [])
        XCTAssertEqual(AgentProvider.recognize(executable: "/usr/local/bin/codex-aarch64-apple-darwin"), .codex)
        XCTAssertEqual(AgentProvider.recognize(executable: "/fixture/.local/share/claude/versions/2.1.337"), .claude)
        XCTAssertNil(AgentProvider.recognize(executable: "/fixture/other/versions/2.1.337"))
        XCTAssertNil(AgentProvider.recognize(executable: "/usr/bin/cc"))
    }

    func testInterpreterDetectionUsesLauncherNotArbitraryArguments() {
        XCTAssertEqual(AgentProvider.recognize(executable: "/bin/node", arguments: ["node", "/fixture/@openai/codex/bin/codex.js"]), .codex)
        XCTAssertEqual(AgentProvider.recognize(executable: "/bin/node", arguments: ["node", "/fixture/@google/gemini-cli/dist/index.js"]), .gemini)
        XCTAssertEqual(AgentProvider.recognize(executable: "/bin/node", arguments: ["node", "/fixture/@google/gemini-cli/bundle/gemini.js"]), .gemini)
        XCTAssertEqual(AgentProvider.recognize(executable: "/bin/Python", arguments: ["python", "-I", "-c", "from hermes_cli import main"]), .hermes)
        XCTAssertEqual(AgentProvider.recognize(executable: "/bin/sh", arguments: ["sh", "/fixture/bin/gemini"]), .gemini)
        XCTAssertNil(AgentProvider.recognize(executable: "/bin/sh", arguments: ["sh", "-c", "codex"]))
        XCTAssertNil(AgentProvider.recognize(executable: "/bin/node", arguments: ["node", "some-script.js", "codex"]))
        XCTAssertNil(AgentProvider.recognize(executable: "/bin/python", arguments: ["python", "unrelated.py", "-c", "hermes_cli"]))
        XCTAssertNil(AgentProvider.recognize(executable: "/bin/python", arguments: ["-c", "hermes_cli"]))
    }

    func testCodexModelCatalogReadsOnlyVisibleIDsAndSupportedEffort() {
        let rows = Data(#"{"identity":"private-account","models":[{"slug":"model-a","visibility":"list","supported_reasoning_levels":[{"effort":"high"},{"effort":"unexpected"}]},{"slug":"hidden","visibility":"hide"},{"slug":"bad;command"},{"slug":"model-b"}]}"#.utf8)
        let catalog = AgentModelCatalog.parse(rows, provider: .codex)
        XCTAssertEqual(catalog, [.init(id: "model-a", efforts: ["high"]), .init(id: "model-b", efforts: nil)])
        XCTAssertEqual(AgentModelCatalog.parse(Data("invalid".utf8), provider: .codex), [])
        XCTAssertEqual(AgentModelCatalog.parse(Data(repeating: 0, count: 4 * 1024 * 1024 + 1), provider: .codex), [])
    }

    func testClaudeModelCatalogExtractsOnlyModelIDsFromKnownFields() {
        let rows = Data(#"{"autoCompactOffer":{"private-account":{"claude-sonnet-5-5[1m]":true,"secret":true}},"projects":{"/private/path":{"lastModelUsage":{"claude-opus-5-5":1,"claude-sonnet-5-5":1}}},"unrelated":{"claude-unrelated-7":1}}"#.utf8)
        XCTAssertEqual(AgentModelCatalog.parse(rows, provider: .claude),
                       [.init(id: "claude-opus-5-5", efforts: nil), .init(id: "claude-sonnet-5-5", efforts: nil)])
        XCTAssertEqual(AgentModelCatalog.parse(rows, provider: .hermes), [])
    }

    func testLocalCatalogReadUsesInjectedHomeAndRejectsSymlink() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let codex = home.appendingPathComponent("custom-codex")
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        let cache = codex.appendingPathComponent("models_cache.json")
        try Data(#"{"models":[{"slug":"model-a","visibility":"list"}]}"#.utf8).write(to: cache)
        XCTAssertEqual(AgentModelCatalog.read(provider: .codex, home: home, codexHome: codex).map(\.id), ["model-a"])
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".claude.json"), withDestinationURL: cache)
        XCTAssertEqual(AgentModelCatalog.read(provider: .claude, home: home), [])
    }

    func testModelPreferenceFlagsMatchProviderAndNeverOverrideResume() {
        let prefs = AgentModelPreference(model: "model-1", effort: "high")
        XCTAssertEqual(prefs.arguments(for: .claude), ["--model", "model-1", "--effort", "high"])
        XCTAssertEqual(prefs.arguments(for: .codex), ["--model", "model-1", "-c", "model_reasoning_effort=high"])
        XCTAssertEqual(prefs.arguments(for: .hermes), ["--model", "model-1", "--reasoning", "high"])
        XCTAssertNil(prefs.arguments(for: .openCode))
        XCTAssertNil(prefs.arguments(for: .kiro))
        XCTAssertEqual(prefs.command("claude --continue", for: .claude, resuming: true), "claude --continue")
        XCTAssertEqual(AgentModelPreference(model: "provider/model").arguments(for: .openCode), ["--model", "provider/model"])
        XCTAssertEqual(AgentModelPreference(model: "gemini-model").arguments(for: .gemini), ["--model", "gemini-model"])
    }

    func testModelPreferenceRejectsControlCharactersAndUnrecognizedFlags() {
        for model in ["--flag", "m;touch", "m $(echo x)", "m\nnext", "m\n", "m\"foo", String(repeating: "x", count: 129)] {
            XCTAssertNil(AgentModelPreference(model: model).arguments(for: .claude), model)
        }
        XCTAssertNil(AgentModelPreference(model: "model", effort: "ultra").arguments(for: .claude))
        XCTAssertNil(AgentModelPreference(model: "model").arguments(for: .openCode))
        XCTAssertNil(AgentModelPreference.parse(["-c", "unrelated=true"], for: .codex))
        let data = AgentModelPreference.encode([.codex: .init(model: "model", effort: "high"), .kiro: .init(model: "bad")])
        XCTAssertEqual(AgentModelPreference.load(from: data), [.codex: .init(model: "model", effort: "high")])
    }

    func testProjectPreferencePreservesLegacyMarkersButCanChooseAnyProviderOrShell() {
        XCTAssertEqual(ProjectAgentPreference(storedValue: nil).launchCommand(hasClaudeMd: true, hasAgentsMd: true), "claude")
        XCTAssertEqual(ProjectAgentPreference(storedValue: "invalid").launchCommand(hasClaudeMd: false, hasAgentsMd: true), "opencode")
        XCTAssertNil(ProjectAgentPreference(storedValue: "shell").launchCommand(hasClaudeMd: true, hasAgentsMd: true))
        for provider in AgentProvider.allCases {
            XCTAssertEqual(ProjectAgentPreference(storedValue: provider.rawValue).launchCommand(hasClaudeMd: false, hasAgentsMd: false), provider.launchCommand)
            XCTAssertEqual(ProjectAgentPreference(storedValue: provider.rawValue).launchCommand(hasClaudeMd: true, hasAgentsMd: true), provider.launchCommand)
        }
    }

    func testClaudeMdLaunchesClaude() {
        XCTAssertEqual(AgentLaunchPolicy.resolve(hasClaudeMd: true, hasAgentsMd: false), .claude)
        XCTAssertEqual(AgentLaunchPolicy.resolve(hasClaudeMd: true, hasAgentsMd: false).launchCommand, "claude")
    }

    func testAgentsMdAloneLaunchesOpenCode() {
        XCTAssertEqual(AgentLaunchPolicy.resolve(hasClaudeMd: false, hasAgentsMd: true), .openCode)
        XCTAssertEqual(AgentLaunchPolicy.resolve(hasClaudeMd: false, hasAgentsMd: true).launchCommand, "opencode")
    }

    func testClaudeWinsWhenBothMarkersExist() {
        // Projects carrying both files keep the historical behaviour.
        XCTAssertEqual(AgentLaunchPolicy.resolve(hasClaudeMd: true, hasAgentsMd: true), .claude)
    }

    func testNoMarkerLeavesABareShell() {
        XCTAssertEqual(AgentLaunchPolicy.resolve(hasClaudeMd: false, hasAgentsMd: false), .none)
        XCTAssertNil(AgentLaunchPolicy.none.launchCommand)
    }
}
