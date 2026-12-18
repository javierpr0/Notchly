import XCTest

final class MenuSeparatorsTests: XCTestCase {
    private func kept(_ pattern: String) -> String {
        let flags = pattern.map { $0 == "-" }
        let mask = MenuSeparators.keepMask(isSeparator: flags)
        return String(zip(pattern, mask).filter { $0.1 }.map { $0.0 })
    }

    func testDoubledSeparatorsCollapseToOne() {
        XCTAssertEqual(kept("a--b"), "a-b")
        XCTAssertEqual(kept("a---b"), "a-b")
    }

    func testLeadingAndTrailingSeparatorsAreDropped() {
        XCTAssertEqual(kept("-a"), "a")
        XCTAssertEqual(kept("a-"), "a")
        XCTAssertEqual(kept("--a--"), "a")
    }

    func testWellFormedMenusAreUntouched() {
        XCTAssertEqual(kept("ab-cd-e"), "ab-cd-e")
    }

    func testSeparatorOnlyAndEmptyMenusBecomeEmpty() {
        XCTAssertEqual(kept("---"), "")
        XCTAssertEqual(kept(""), "")
    }
}
