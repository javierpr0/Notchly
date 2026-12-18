import XCTest

final class CommandPaletteStateTests: XCTestCase {
    func testListedCommandsMeanNoEmptyState() {
        XCTAssertEqual(PaletteEmptyState.of(totalCommands: 10, visibleCommands: 3), .none)
    }

    func testNoCommandsAtAllSaysNothingIsSaved() {
        XCTAssertEqual(PaletteEmptyState.of(totalCommands: 0, visibleCommands: 0), .noSavedCommands)
    }

    func testSearchWithoutHitsSaysNoMatches() {
        XCTAssertEqual(PaletteEmptyState.of(totalCommands: 10, visibleCommands: 0), .noMatches)
    }
}
