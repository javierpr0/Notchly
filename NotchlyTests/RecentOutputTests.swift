import XCTest

@MainActor
final class RecentOutputTests: XCTestCase {
    func testRecentOutputCaptureIsBoundedAndSanitized() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let privacy = PrivacyPreferences(initial: .init(terminalOutput: true))
        let manager = SessionHistoryManager(baseDir: root, privacy: privacy)
        let pane = UUID()
        let lines = (0..<600).map { "line \($0) " + String(repeating: "x", count: 150) }.joined(separator: "\n")
        let output = lines + "\n\u{001B}[31mLAST\u{001B}[0m\u{202E}"
        try Data(output.utf8).write(to: manager.logPath(for: pane))
        let result: Result<String, Error> = await withCheckedContinuation { continuation in
            manager.readRecentHistoryAsync(for: pane) { continuation.resume(returning: $0) }
        }
        let text = try result.get()
        XCTAssertLessThanOrEqual(text.utf8.count, 64 * 1024)
        XCTAssertLessThanOrEqual(text.components(separatedBy: "\n").count, 300)
        XCTAssertFalse(text.contains("line 0 "))
        XCTAssertTrue(text.hasSuffix("LAST"))
        XCTAssertFalse(text.contains("\u{001B}"))
        XCTAssertFalse(text.contains("\u{202E}"))
        privacy.set(false, for: .terminalOutput)
        let disabled: Result<String, Error> = await withCheckedContinuation { continuation in
            manager.readRecentHistoryAsync(for: pane) { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(try disabled.get(), "")
    }

    func testPreviousOutputCacheEvictsAndClears() {
        var cache = RecentOutputCache(limit: 2)
        let first = UUID(), second = UUID(), third = UUID()
        cache.set("one", for: first)
        cache.set("two", for: second)
        cache.set("three", for: third)
        XCTAssertNil(cache[first])
        XCTAssertEqual(cache[second], "two")
        XCTAssertEqual(cache[third], "three")
        cache.set("", for: second)
        XCTAssertNil(cache[second])
        cache.clear()
        XCTAssertNil(cache[third])
    }
}
