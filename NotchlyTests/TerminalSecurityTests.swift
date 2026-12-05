import XCTest
import Foundation

@MainActor
final class TerminalSecurityTests: XCTestCase {
    private func fixture() throws -> (URL, UserDefaults) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let name = "NotchlyTests.Security.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: name)
        }
        return (root, defaults)
    }

    private func write(_ data: String, to root: URL) throws {
        try Data(data.utf8).write(to: root.appendingPathComponent(".notchy.json"))
    }

    func testWebAndMailLinksAllowUnicodeEncodedSpacesAndLocalDevServers() {
        for link in ["https://example.com", "HTTP://localhost:3000/a", "http://127.0.0.1:8080",
                     "http://[::1]:3000", "https://example.com/a%20b?q=€", "https://münich.example/path",
                     "mailto:dev@example.com", "MAILTO:dev@example.com?subject=Hello%20world",
                     "mailto:dev@example.com?subject=Issue%20%231"] {
            XCTAssertNotNil(TerminalLinkPolicy.url(from: link), link)
        }
    }

    func testEveryOtherSchemeIncludingLocalApplicationURLsIsRejected() {
        for link in ["javascript:alert(1)", "data:text/html,test", "file:///tmp/file", "vscode://file/tmp/file",
                     "cursor://file/tmp/file", "ssh://host", "ftp://host", "ftps://host", "smb://host/share",
                     "x-apple.systempreferences:privacy", "tel:123", "custom://host", "//example.com", "example.com"] {
            XCTAssertNil(TerminalLinkPolicy.url(from: link), link)
        }
    }

    func testMalformedObfuscatedCredentialedAndOversizeLinksFailClosed() {
        for link in ["https:", "https:/example.com", "https:///", "https://user:password@example.com",
                     "https://trusted.example@evil.example", "https://example.com:0", "https://example.com:65536",
                     "mailto:", "mailto://evil.example/recipient", "mailto:recipient", "mailto:dev@example.com#fragment", "MAILTO:dev@example.com#",
                     "mailto:dev@example.com%23fragment", "mailto:dev@example.com?subject=test#fragment",
                     " https://example.com", "https://example.com\n", "https://exa\tmple.com", "https://example.com/%0d%0a",
                     "https://example.com/%00", "https://example.com/%1b", "https://example.com/%ZZ", "%68ttps://example.com",
                     "https://example.com/\u{202e}evil", "https://example.com/" + String(repeating: "x", count: 16_384)] {
            XCTAssertNil(TerminalLinkPolicy.url(from: link), link)
        }
    }

    func testLinkActivationNeedsEveryGestureAndOwnerGate() {
        XCTAssertTrue(TerminalLinkActivation(commandPressed: true, isMouseClick: true, sameWindow: true, liveTerminal: true).allowsOpening)
        for flags in [(false, true, true, true), (true, false, true, true), (true, true, false, true), (true, true, true, false)] {
            XCTAssertFalse(TerminalLinkActivation(commandPressed: flags.0, isMouseClick: flags.1, sameWindow: flags.2, liveTerminal: flags.3).allowsOpening)
        }
    }

    func testLocalPathActionsCannotOpenRemoteFileAuthorities() {
        XCTAssertEqual(TerminalLinkPolicy.localFileURL(from: "file:///tmp/a%20b")?.path, "/tmp/a b")
        XCTAssertEqual(TerminalLinkPolicy.localFileURL(from: "file://localhost/tmp/a")?.path, "/tmp/a")
        for link in ["file://server/tmp/a", "file://user@localhost/tmp/a", "file://localhost:123/tmp/a", "https://host/tmp/a"] {
            XCTAssertNil(TerminalLinkPolicy.localFileURL(from: link), link)
        }
    }

    func testTrustPersistsOnlyTheInspectedFingerprintAndReusesIdenticalBytes() async throws {
        let (root, defaults) = try fixture()
        try write(#"{"command":"echo fixture","env":{"TEST":"one"}}"#, to: root)
        var prompts = 0
        let first = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { snapshot in
            prompts += 1
            XCTAssertEqual(snapshot.config.command, "echo fixture")
            XCTAssertEqual(snapshot.fingerprint.count, 64)
            return .trust
        })
        XCTAssertEqual(first?.command, "echo fixture")
        let snapshot = try XCTUnwrap(ProjectConfig.inspect(from: root.path))
        XCTAssertEqual(defaults.dictionary(forKey: ProjectTrustStore.trustedKey) as? [String: String], [snapshot.canonicalDirectory: snapshot.fingerprint])
        let second = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in prompts += 1; return .skip })
        XCTAssertEqual(second, first)
        XCTAssertEqual(prompts, 1)
    }

    func testAllByteChangesRequireRenewalIncludingUnknownFieldsAndFormatting() async throws {
        let (root, defaults) = try fixture()
        let versions = [#"{"command":"one"}"#, #"{"command":"two"}"#, #"{"command":"two","shell":"/bin/bash"}"#,
                        #"{"command":"two","shell":"/bin/bash","env":{"KEY":"value"}}"#,
                        #"{"command":"two","shell":"/bin/bash","env":{"KEY":"other"}}"#,
                        #"{"command":"two","shell":"/bin/bash","env":{"KEY":"other"},"unknown":true}"#,
                        #" {"command":"two","shell":"/bin/bash","env":{"KEY":"other"},"unknown":true} "#]
        var prompts = 0
        for version in versions {
            try write(version, to: root)
            let config = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in prompts += 1; return .trust })
            XCTAssertNotNil(config)
        }
        XCTAssertEqual(prompts, versions.count)
    }

    func testLegacyTrustAndDismissalsCannotAuthorizeNewConfig() async throws {
        let (root, defaults) = try fixture()
        try write(#"{"command":"unreviewed"}"#, to: root)
        defaults.set([root.path], forKey: "trustedProjectPaths")
        defaults.set([root.path], forKey: "dismissedProjectPaths")
        var prompts = 0
        let config = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in prompts += 1; return .skip })
        XCTAssertNil(config)
        XCTAssertEqual(prompts, 1)
        XCTAssertNil(defaults.object(forKey: ProjectTrustStore.trustedKey))
    }

    func testDismissalSuppressesOnlyTheSameVersion() async throws {
        let (root, defaults) = try fixture()
        try write(#"{"command":"first"}"#, to: root)
        var prompts = 0
        for _ in 0..<2 {
            let config = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in prompts += 1; return .dismiss })
            XCTAssertNil(config)
        }
        XCTAssertEqual(prompts, 1)
        try write(#"{"command":"changed"}"#, to: root)
        let changed = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in prompts += 1; return .trust })
        XCTAssertEqual(changed?.command, "changed")
        XCTAssertEqual(prompts, 2)
        XCTAssertEqual((defaults.dictionary(forKey: ProjectTrustStore.dismissedKey) as? [String: String])?.count, 0)
    }

    func testSkipDoesNotSilenceFutureRequestsOrPersistApproval() async throws {
        let (root, defaults) = try fixture()
        try write(#"{"command":"fixture"}"#, to: root)
        var prompts = 0
        for _ in 0..<2 {
            let config = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in prompts += 1; return .skip })
            XCTAssertNil(config)
        }
        XCTAssertEqual(prompts, 2)
        XCTAssertNil(defaults.object(forKey: ProjectTrustStore.trustedKey))
        XCTAssertNil(defaults.object(forKey: ProjectTrustStore.dismissedKey))
    }

    func testMutationWhilePromptingCannotApplyOrTrustUnreviewedBytes() async throws {
        let (root, defaults) = try fixture()
        try write(#"{"command":"reviewed"}"#, to: root)
        let stale = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { snapshot in
            XCTAssertEqual(snapshot.config.command, "reviewed")
            do { try self.write(#"{"command":"changed"}"#, to: root) }
            catch { XCTFail("fixture write failed: \(error)"); return .skip }
            return .trust
        })
        XCTAssertNil(stale)
        XCTAssertNil(defaults.object(forKey: ProjectTrustStore.trustedKey))
        let changed = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { snapshot in
            XCTAssertEqual(snapshot.config.command, "changed")
            return .trust
        })
        XCTAssertEqual(changed?.command, "changed")
    }

    func testRemovedFileDuringPromptCannotPersistTrust() async throws {
        let (root, defaults) = try fixture()
        try write(#"{"command":"fixture"}"#, to: root)
        let result = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in
            do { try FileManager.default.removeItem(at: root.appendingPathComponent(".notchy.json")) }
            catch { XCTFail("fixture removal failed: \(error)"); return .skip }
            return .trust
        })
        XCTAssertNil(result)
        XCTAssertNil(defaults.object(forKey: ProjectTrustStore.trustedKey))
    }

    func testStaleOwnerAfterPromptCannotApplyOrPersistTrust() async throws {
        let (root, defaults) = try fixture()
        try write(#"{"command":"fixture"}"#, to: root)
        var current = true
        let result = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in current = false; return .trust }, isCurrent: { current })
        XCTAssertNil(result)
        XCTAssertNil(defaults.object(forKey: ProjectTrustStore.trustedKey))
    }

    func testCancellationAfterPromptCannotPersistTrust() async throws {
        let (root, defaults) = try fixture()
        try write(#"{"command":"fixture"}"#, to: root)
        let task = Task {
            await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return .trust
            })
        }
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertNil(defaults.object(forKey: ProjectTrustStore.trustedKey))
    }

    func testSessionRemovalRestartAndSleepDuringApprovalDiscardConfig() async throws {
        let (root, defaults) = try fixture()
        try write(#"{"command":"fixture"}"#, to: root)
        for mutation in 0..<3 {
            var owners = [TerminalSession(projectName: "fixture")]
            let pane = owners[0].focusedPaneId
            let generation = owners[0].generation
            let result = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in
                switch mutation {
                case 0: owners.removeAll()
                case 1: owners[0].generation += 1
                default: owners[0].isSleeping = true
                }
                return .trust
            }, isCurrent: {
                owners.contains { !$0.isSleeping && $0.generation == generation && $0.splitRoot.allPaneIds.contains(pane) }
            })
            XCTAssertNil(result)
            XCTAssertNil(defaults.object(forKey: ProjectTrustStore.trustedKey))
        }
    }

    func testCanonicalAliasesReuseTrustButDifferentProjectsDoNot() async throws {
        let (root, defaults) = try fixture()
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        for directory in [first, second] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try write(#"{"command":"same bytes"}"#, to: directory)
        }
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)
        _ = await ProjectTrustStore.loadTrustedConfig(from: first.path, defaults: defaults, prompt: { _ in .trust })
        let aliasConfig = await ProjectTrustStore.loadTrustedConfig(from: alias.path, defaults: defaults, prompt: { _ in XCTFail("alias should share approved bytes"); return .skip })
        XCTAssertEqual(aliasConfig?.command, "same bytes")
        var prompts = 0
        let other = await ProjectTrustStore.loadTrustedConfig(from: second.path, defaults: defaults, prompt: { _ in prompts += 1; return .skip })
        XCTAssertNil(other)
        XCTAssertEqual(prompts, 1)
    }

    func testRevocationRequiresApprovalAgain() async throws {
        let (root, defaults) = try fixture()
        try write(#"{"command":"fixture"}"#, to: root)
        _ = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in .trust })
        await ProjectTrustStore.revokeTrust(for: root.path, defaults: defaults)
        var prompts = 0
        let result = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in prompts += 1; return .skip })
        XCTAssertNil(result)
        XCTAssertEqual(prompts, 1)
    }

    func testInvalidOrMissingConfigCannotReusePreviouslyTrustedFields() async throws {
        let (root, defaults) = try fixture()
        try write(#"{"command":"approved"}"#, to: root)
        _ = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in .trust })
        for invalid in ["broken json", "[]", #"{"command":123}"#, #"{"env":{"KEY":123}}"#, String(repeating: " ", count: 65_537)] {
            try write(invalid, to: root)
            let result = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in XCTFail("invalid config prompted"); return .trust })
            XCTAssertNil(result)
        }
        try FileManager.default.removeItem(at: root.appendingPathComponent(".notchy.json"))
        let absent = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in XCTFail("missing config prompted"); return .trust })
        XCTAssertNil(absent)
    }

    func testAliasTargetChangedDuringApprovalCannotReuseTrustAcrossProjects() async throws {
        let (root, defaults) = try fixture()
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        for directory in [first, second] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try write(#"{"command":"same bytes"}"#, to: directory)
        }
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)
        let result = await ProjectTrustStore.loadTrustedConfig(from: alias.path, defaults: defaults, prompt: { _ in
            do {
                try FileManager.default.removeItem(at: alias)
                try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: second)
            } catch { XCTFail("alias fixture failed: \(error)"); return .skip }
            return .trust
        })
        XCTAssertNil(result)
        XCTAssertNil(defaults.object(forKey: ProjectTrustStore.trustedKey))
    }

    func testDismissalOfNewVersionRemovesPreviousApproval() async throws {
        let (root, defaults) = try fixture()
        try write(#"{"command":"first"}"#, to: root)
        _ = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in .trust })
        try write(#"{"command":"second"}"#, to: root)
        let dismissed = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in .dismiss })
        XCTAssertNil(dismissed)
        XCTAssertEqual((defaults.dictionary(forKey: ProjectTrustStore.trustedKey) as? [String: String])?.count, 0)
        try write(#"{"command":"first"}"#, to: root)
        var prompts = 0
        let reverted = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in prompts += 1; return .skip })
        XCTAssertNil(reverted)
        XCTAssertEqual(prompts, 1)
    }

    func testConcurrentRequestsCannotNestTrustPrompts() async throws {
        let (root, defaults) = try fixture()
        try write(#"{"command":"fixture"}"#, to: root)
        let entered = expectation(description: "first prompt entered")
        var continuation: CheckedContinuation<ProjectTrustDecision, Never>?
        let first = Task {
            await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in
                await withCheckedContinuation { saved in continuation = saved; entered.fulfill() }
            })
        }
        await fulfillment(of: [entered], timeout: 2)
        let second = await ProjectTrustStore.loadTrustedConfig(from: root.path, defaults: defaults, prompt: { _ in XCTFail("nested prompt"); return .trust })
        XCTAssertNil(second)
        continuation?.resume(returning: .trust)
        let accepted = await first.value
        XCTAssertEqual(accepted?.command, "fixture")
    }
}

@MainActor
final class TerminalLinkRecognizerTests: XCTestCase {
    func testSingleClickDoesNotConsumeSelectionGesture() {
        XCTAssertTrue(TerminalLinkRecognizer.isClick(distance: 0, elapsed: 0.2, clickCount: 1, selectedText: false))
        XCTAssertFalse(TerminalLinkRecognizer.isClick(distance: 12, elapsed: 0.2, clickCount: 1, selectedText: false))
        XCTAssertFalse(TerminalLinkRecognizer.isClick(distance: 0, elapsed: 0.2, clickCount: 2, selectedText: false))
        XCTAssertFalse(TerminalLinkRecognizer.isClick(distance: 0, elapsed: 0.2, clickCount: 1, selectedText: true))
    }

    func testWrappedVisibleLinkAndPath() {
        let rows = ["https://exam", "ple.com/a   "]
        XCTAssertEqual(TerminalLinkRecognizer.token(rows: rows, row: 1, column: 3, columns: 12), "https://example.com/a")
        XCTAssertNotNil(TerminalLinkRecognizer.webURL("www.example.com"))
        XCTAssertNil(TerminalLinkRecognizer.webURL("mailto:x@example.com"))
        XCTAssertNil(TerminalLinkRecognizer.webURL("javascript:alert(1)"))
        XCTAssertEqual(TerminalLinkRecognizer.token(rows: ["src/verylong", "file.sw:9:3 "], row: 0, column: 4, columns: 12), "src/verylongfile.sw:9:3")
    }
}
