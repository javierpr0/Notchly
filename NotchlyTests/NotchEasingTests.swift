import XCTest

final class NotchEasingTests: XCTestCase {
    func testSpringStartsAtZeroAndOvershootsBeforeSettling() {
        XCTAssertEqual(NotchEasing.ease(0, reduceMotion: false), 0, accuracy: 0.0001)
        let samples = stride(from: 0.0, through: 1.0, by: 0.01).map { NotchEasing.ease($0, reduceMotion: false) }
        XCTAssertGreaterThan(samples.max() ?? 0, 1.0)
        XCTAssertEqual(NotchEasing.ease(1, reduceMotion: false), 1.0, accuracy: 0.01)
    }

    func testReducedMotionNeverOvershootsAndOnlyRises() {
        let samples = stride(from: 0.0, through: 1.0, by: 0.01).map { NotchEasing.ease($0, reduceMotion: true) }
        XCTAssertEqual(samples.first ?? -1, 0, accuracy: 0.0001)
        XCTAssertEqual(samples.last ?? -1, 1, accuracy: 0.0001)
        XCTAssertLessThanOrEqual(samples.max() ?? 2, 1.0)
        XCTAssertEqual(samples, samples.sorted())
    }

    func testReducedMotionClampsOutOfRangeProgress() {
        XCTAssertEqual(NotchEasing.ease(-0.5, reduceMotion: true), 0, accuracy: 0.0001)
        XCTAssertEqual(NotchEasing.ease(1.5, reduceMotion: true), 1, accuracy: 0.0001)
    }
}
