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
        XCTAssertEqual(AgentProvider.recognize(executable: "/bin/Python", arguments: ["python", "-I", "-c", "from hermes_cli import main"]), .hermes)
        XCTAssertEqual(AgentProvider.recognize(executable: "/bin/sh", arguments: ["sh", "/fixture/bin/gemini"]), .gemini)
        XCTAssertNil(AgentProvider.recognize(executable: "/bin/sh", arguments: ["sh", "-c", "codex"]))
        XCTAssertNil(AgentProvider.recognize(executable: "/bin/node", arguments: ["node", "some-script.js", "codex"]))
        XCTAssertNil(AgentProvider.recognize(executable: "/bin/python", arguments: ["python", "unrelated.py", "-c", "hermes_cli"]))
        XCTAssertNil(AgentProvider.recognize(executable: "/bin/python", arguments: ["-c", "hermes_cli"]))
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
