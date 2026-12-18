import XCTest

final class PopoverMetricsTests: XCTestCase {
    func testTallScreensAreNotCappedSoTheWholeListFits() {
        XCTAssertEqual(PopoverMetrics.settingsMaxHeight(visibleScreenHeight: 1055), 975)
        XCTAssertEqual(PopoverMetrics.settingsMaxHeight(visibleScreenHeight: 2000), 1920)
    }

    func testTypicalLaptopLeavesRoomForThePanelChrome() {
        XCTAssertEqual(PopoverMetrics.settingsMaxHeight(visibleScreenHeight: 800), 720)
    }

    func testTinyScreensStillGetAUsableScrollingArea() {
        XCTAssertEqual(PopoverMetrics.settingsMaxHeight(visibleScreenHeight: 300), 240)
    }
}
