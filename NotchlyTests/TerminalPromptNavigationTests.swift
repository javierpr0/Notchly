import XCTest

@MainActor
final class TerminalPromptNavigationTests: XCTestCase {
    func testBoxedMultilinePromptAndLiveComposerExcluded() {
        let text = "│ ❯ first line │\n│ second line │\nAnswer\n› another prompt\nResult\n❯ live draft\n\n"
        let index = TerminalPromptNavigation.scan(Data(text.utf8), visibleRows: 2, cursorY: 0)
        XCTAssertEqual(index.turns.map(\.row), [0, 3])
        XCTAssertEqual(index.turns.first?.title, "first line second line")
        XCTAssertEqual(index.turns.first?.snippet, "Answer")
        XCTAssertEqual(index.turns.last?.title, "another prompt")
    }

    func testTrimmedScrollbackRevalidatesUniquePromptAndRejectsAmbiguity() throws {
        let original = Data("Old output\n❯ target\nanswer\n❯ live\n\n".utf8)
        let index = TerminalPromptNavigation.scan(original, visibleRows: 2, cursorY: 0)
        let target = try XCTUnwrap(index.turns.first)
        XCTAssertEqual(target.row, 1)
        let trimmed = TerminalPromptNavigation.scan(Data("❯ target\nanswer\n❯ live\n\n".utf8), visibleRows: 2, cursorY: 0)
        XCTAssertEqual(TerminalPromptNavigation.target(target, originalFingerprint: index.fingerprint, current: trimmed, visibleRows: 2), 0)
        let duplicate = TerminalPromptNavigation.scan(Data("❯ target\nanswer\n❯ target\nanswer\n❯ live\n\n".utf8), visibleRows: 2, cursorY: 0)
        XCTAssertNil(TerminalPromptNavigation.target(target, originalFingerprint: index.fingerprint, current: duplicate, visibleRows: 2))
        let removed = TerminalPromptNavigation.scan(Data("unrecognized output\n\n".utf8), visibleRows: 2, cursorY: 0)
        XCTAssertTrue(removed.turns.isEmpty)
    }

    func testScanBoundsRowsAndIgnoresPlaceholder() {
        let old = "❯ very old\n" + String(repeating: "output\n", count: 2_100)
        let data = Data((old + "❯ recent\nresult\n❯ Ask anything\n\n").utf8)
        let index = TerminalPromptNavigation.scan(data, visibleRows: 2, cursorY: 0)
        XCTAssertEqual(index.turns.map(\.title), ["recent"])
    }
}
