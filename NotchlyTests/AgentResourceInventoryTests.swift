import XCTest

@MainActor
final class AgentResourceInventoryTests: XCTestCase {
    private func fixture(_ body: (URL, URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("resources-" + UUID().uuidString)
        let home = root.appendingPathComponent("home")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root, home, project)
    }

    private func write(_ root: URL, _ path: String, _ text: String) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func skill(_ root: URL, _ directory: String, _ name: String) throws {
        try write(root, directory + "/SKILL.md", "---\nname: " + name + "\ndescription: >\n  Fixture description\n  second line\n---\nNever read body")
    }

    func testProjectPrecedenceAndClaudePluginState() throws {
        try fixture { _, home, project in
            try skill(project, ".agents/skills/local", "duplicate")
            try skill(home, ".claude/skills/shared", "duplicate")
            try skill(home, ".claude/skills/other", "other")
            let cache = home.appendingPathComponent(".claude/plugins/cache/demo")
            try skill(cache, "skills/child", "child")
            try write(cache, ".claude-plugin/plugin.json", #"{"description":"Plugin description","token":"never-display"}"#)
            let installed: [String: Any] = ["plugins": ["demo@market": [["scope": "user", "installPath": cache.path]], "foreign@market": [["scope":"project","projectPath": home.path,"installPath":cache.path]]]]
            try JSONSerialization.data(withJSONObject: installed).write(to: home.appendingPathComponent(".claude/plugins/installed_plugins.json"))
            try write(home, ".claude/settings.json", #"{"enabledPlugins":{"demo@market":true},"token":"never-display"}"#)
            try write(project, ".claude/settings.local.json", #"{"enabledPlugins":{"demo@market":false}}"#)
            let report = try AgentResourceScanner.scan(project: project, home: home, environment: [:], provider: .claude, includeSystemRoots: false)
            let duplicates = report.resources.filter { $0.name == "duplicate" }
            XCTAssertEqual(duplicates.map(\.state), [.available, .shadowed])
            XCTAssertEqual(duplicates.first?.scope, "project")
            XCTAssertEqual(duplicates.first?.description, "Fixture description second line")
            XCTAssertEqual(report.resources.first { $0.name == "demo@market" }?.state, .disabled)
            XCTAssertEqual(report.resources.first { $0.name == "demo@market" }?.description, "Plugin description")
            XCTAssertFalse(report.resources.contains { $0.name == "foreign@market" || $0.name.contains(":child") })
            XCTAssertFalse(report.resources.contains { $0.description.contains("never-display") || $0.description.contains("Never read body") })
        }
    }

    func testOpenCodeCustomPathsAndProjectBoundaries() throws {
        try fixture { root, home, project in
            try skill(project, "custom skills/allowed", "allowed")
            try skill(root, "outside/secret", "outside")
            try write(project, "opencode.jsonc", """
            {
              // local configuration
              "skills": {"paths": ["custom skills", "../outside",]},
              "plugin": ["demo-plugin",],
              "provider": {"example": {"key":"never-display"}},
            }
            """)
            let skills = project.appendingPathComponent(".agents/skills")
            try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: skills.appendingPathComponent("escape"), withDestinationURL: root.appendingPathComponent("outside"))
            let report = try AgentResourceScanner.scan(project: project, home: home, environment: [:], provider: .openCode, includeSystemRoots: false)
            XCTAssertEqual(Set(report.resources.map(\.name)), ["allowed", "demo-plugin"])
            XCTAssertTrue(report.partial)
            XCTAssertEqual(report.resources.first { $0.kind == .plugin }?.state, .configured)
        }
    }

    func testCodexConfiguredCacheAndExplicitHome() throws {
        try fixture { root, home, project in
            let codex = root.appendingPathComponent("custom-codex")
            try write(codex, "config.toml", """
            [plugins."demo@market"]
            enabled = true
            [plugins."off@market"]
            enabled = false
            [plugins."missing@market"]
            enabled = true
            """)
            try write(codex, "plugins/cache/market/demo/1.0/.codex-plugin/plugin.json", #"{"description":"Old"}"#)
            try write(codex, "plugins/cache/market/demo/2.0/.codex-plugin/plugin.json", #"{"description":"Latest"}"#)
            try skill(codex, "plugins/cache/market/demo/2.0/skills/child", "child")
            try skill(codex, "skills/.system/system", "system")
            let report = try AgentResourceScanner.scan(project: project, home: home, environment: ["CODEX_HOME": codex.path], provider: .codex, includeSystemRoots: false)
            XCTAssertEqual(report.resources.first { $0.name == "demo@market" }?.description, "Latest")
            XCTAssertEqual(report.resources.first { $0.name == "demo@market" }?.state, .enabled)
            XCTAssertEqual(report.resources.first { $0.name == "off@market" }?.state, .disabled)
            XCTAssertEqual(report.resources.first { $0.name == "missing@market" }?.state, .unavailable)
            XCTAssertTrue(report.resources.contains { $0.name == "demo@market:child" })
            XCTAssertTrue(report.resources.contains { $0.name == "system" })
        }
    }

    func testPluginCacheVersionEnumerationIsBounded() throws {
        try fixture { _, home, project in
            try write(home, ".codex/config.toml", "[plugins.\"demo@market\"]\nenabled = true\n")
            let cache = home.appendingPathComponent(".codex/plugins/cache/market/demo")
            for number in 0...500 {
                try FileManager.default.createDirectory(at: cache.appendingPathComponent(String(number)), withIntermediateDirectories: true)
            }
            let report = try AgentResourceScanner.scan(project: project, home: home, environment: [:], provider: .codex, includeSystemRoots: false)
            XCTAssertTrue(report.partial)
            XCTAssertEqual(report.resources.filter { $0.kind == .plugin }.count, 1)
        }
    }

    func testBoundedMetadataAndConfigSymlink() throws {
        try fixture { root, home, project in
            try write(root, "outside/settings.json", #"{"enabledPlugins":{"outside@market":true}}"#)
            try FileManager.default.createSymbolicLink(at: project.appendingPathComponent(".claude"), withDestinationURL: root.appendingPathComponent("outside"))
            try write(home, ".claude/settings.json", String(repeating: "x", count: 1_048_577))
            try write(home, ".agents/skills/large/SKILL.md", "---\nname: large\ndescription: " + String(repeating: "a", count: 40_000))
            let report = try AgentResourceScanner.scan(project: project, home: home, environment: [:], provider: .claude, includeSystemRoots: false)
            XCTAssertTrue(report.partial)
            XCTAssertEqual(report.resources.map(\.name), ["large"])
            XCTAssertEqual(report.resources.first?.description, "")
            let bounded = AgentResourceScanner.frontmatter("---\nname: sample\ndescription: " + String(repeating: "b", count: 500) + "\n---\nprivate body", fallback: "sample")
            XCTAssertEqual(bounded.1.count, 400)
        }
    }
}
