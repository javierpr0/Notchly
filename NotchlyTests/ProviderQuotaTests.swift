import XCTest

private actor QuotaCalls {
    var count = 0
    func read() -> Result<QuotaReading, QuotaFailure> {
        count += 1
        return .failure(.rateLimited(nil))
    }
}

@MainActor
final class ProviderQuotaTests: XCTestCase {
    func testDocumentedProviderMappingsAndMissingWindows() throws {
        let now = Date(timeIntervalSince1970: 2000)
        let claude = try XCTUnwrap(ProviderQuotaParser.parse(Data(#"{"observedAt":1990,"rate_limits":{"five_hour":{"used_percentage":23,"resets_at":3000},"seven_day":{"used_percentage":41,"resets_at":4000}}}"#.utf8), provider: .claude, now: now))
        XCTAssertEqual(claude.windows.map(\.minutes), [300, 10_080])
        XCTAssertEqual(claude.windows.first?.usedPercent, 23)
        XCTAssertEqual(claude.observedAt.timeIntervalSince1970, 1990)
        let go = try XCTUnwrap(ProviderQuotaParser.parse(Data(#"{"usage":{"rolling":{"percent":30,"resetsAt":"2026-11-21T15:00:00.000Z"},"monthly":{"percent":120}}}"#.utf8), provider: .openCode, now: now))
        XCTAssertEqual(go.windows.map(\.minutes), [300, 43_200])
        XCTAssertEqual(go.windows.last?.usedPercent, 100)
        XCTAssertNotNil(go.windows.first?.resetsAt)
        let codex = try XCTUnwrap(ProviderQuotaParser.parse(Data(#"{"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":15}},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":25,"windowDurationMins":15}},"other":{"limitName":"Other","primary":{"usedPercent":42,"windowDurationMins":60}}}}"#.utf8), provider: .codex, now: now))
        XCTAssertEqual(codex.windows.map(\.minutes), [15, 60])
        XCTAssertEqual(codex.windows.last?.scope, "Other")
        XCTAssertNil(ProviderQuotaParser.parse(Data(#"{"usage":{"rolling":{"percent":true}}}"#.utf8), provider: .openCode))
        XCTAssertNil(ProviderQuotaParser.parse(Data("{}".utf8), provider: .claude))
    }

    func testClaudeVisibleReadingDoesNotInventResetTimes() throws {
        let reading = try XCTUnwrap(ProviderQuotaParser.claudeVisible("[Model] | 5h: 23% 7d: 41%"))
        XCTAssertEqual(reading.windows.map(\.usedPercent), [23, 41])
        XCTAssertTrue(reading.windows.allSatisfy { $0.resetsAt == nil })
        let usage = try XCTUnwrap(ProviderQuotaParser.claudeVisible("Current session\n27% used\nCurrent week (all models)\n44% used"))
        XCTAssertEqual(usage.windows.map(\.usedPercent), [27, 44])
        XCTAssertNil(ProviderQuotaParser.claudeVisible("unrelated percent 42%"))
    }

    func testHTTPContractAndCredentialsRemainScopedToOpenCode() throws {
        let key = try XCTUnwrap(ProviderQuotaLoader.openCodeKey(Data(#"{"opencode-go":{"type":"api","key":"fixture"},"other":{"key":"other"}}"#.utf8), fallback: nil))
        XCTAssertEqual(key, "fixture")
        XCTAssertNil(ProviderQuotaLoader.openCodeKey(Data(#"{"opencode-go":{"type":"oauth","key":"bad"}}"#.utf8), fallback: nil))
        XCTAssertNil(ProviderQuotaLoader.openCodeKey(nil, fallback: "bad\nkey"))
        let request = ProviderQuotaLoader.request(key: key)
        XCTAssertEqual(request.url?.absoluteString, "https://opencode.ai/inference/go/v1/usage")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Referer"))
        XCTAssertNil(request.value(forHTTPHeaderField: "User-Agent"))
        let now = Date(timeIntervalSince1970: 100)
        let throttled = ProviderQuotaLoader.interpretHTTP(status: 429, data: Data(), retryAfter: "300", now: now)
        XCTAssertEqual(throttled, .failure(.rateLimited(now.addingTimeInterval(300))))
        XCTAssertEqual(ProviderQuotaLoader.interpretHTTP(status: 302, data: Data(), retryAfter: nil), .failure(.network))
        XCTAssertEqual(ProviderQuotaLoader.interpretHTTP(status: 401, data: Data(), retryAfter: nil), .failure(.authentication))
        XCTAssertEqual(ProviderQuotaLoader.interpretHTTP(status: 403, data: Data(), retryAfter: nil), .failure(.unavailable))
    }

    func testSharedCooldownAndRevocation() async {
        let cache = ProviderQuotaCache(), calls = QuotaCalls()
        let start = Date(timeIntervalSince1970: 1000)
        _ = await cache.refresh(.openCode, enabled: false, at: start) { await calls.read() }
        let disabledCount = await calls.count
        XCTAssertEqual(disabledCount, 0)
        let first = await cache.refresh(.openCode, enabled: true, at: start) { await calls.read() }
        XCTAssertEqual(first.nextAllowed, start.addingTimeInterval(300))
        _ = await cache.refresh(.openCode, enabled: true, at: start.addingTimeInterval(20)) { await calls.read() }
        let during = await calls.count
        XCTAssertEqual(during, 1)
        await cache.disable(.openCode)
        _ = await cache.refresh(.openCode, enabled: true, at: start.addingTimeInterval(50)) { await calls.read() }
        let still = await calls.count
        XCTAssertEqual(still, 1)
        let second = await cache.refresh(.openCode, enabled: true, at: start.addingTimeInterval(301)) { await calls.read() }
        XCTAssertEqual(second.nextAllowed, start.addingTimeInterval(901))
    }

    func testCodexProbeUsesOnlyInitializationAndQuotaRPC() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("fixture-cli")
        let script = """
            #!/bin/sh
            IFS= read -r init
            case "$init" in *'"method":"initialize"'*) ;; *) exit 3;; esac
            printf '%s\\n' '{"id":1,"result":{}}'
            IFS= read -r notify
            case "$notify" in *'"method":"initialized"'*) ;; *) exit 4;; esac
            IFS= read -r read
            case "$read" in *'"method":"account/rateLimits/read"'*) ;; *) exit 5;; esac
            printf '%s\\n' '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":17,"windowDurationMins":300}}}}'
            """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let result = try CodexQuotaProbe.read(executable: executable.path, directory: root, environment: ["PATH": "/usr/bin:/bin"], timeout: 2)
        XCTAssertEqual(try result.get().windows.first?.usedPercent, 17)
    }
}

final class QuotaSeverityTests: XCTestCase {
    func testBelowSeventyPercentIsNormal() {
        XCTAssertEqual(QuotaSeverity.level(usedPercent: 0), .normal)
        XCTAssertEqual(QuotaSeverity.level(usedPercent: 69.9), .normal)
    }

    func testSeventyUpToNinetyIsWarning() {
        XCTAssertEqual(QuotaSeverity.level(usedPercent: 70), .warning)
        XCTAssertEqual(QuotaSeverity.level(usedPercent: 89.9), .warning)
    }

    func testNinetyAndAboveIsCritical() {
        XCTAssertEqual(QuotaSeverity.level(usedPercent: 90), .critical)
        XCTAssertEqual(QuotaSeverity.level(usedPercent: 100), .critical)
    }
}
