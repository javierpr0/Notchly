import XCTest

final class GPURenderPolicyTests: XCTestCase {

    // MARK: - shouldUseGPU

    /// Metal is opt-in: SwiftTerm documents it as experimental, and it caused
    /// caret drift, ragged block glyphs and misplaced output on a 1x display.
    func testDefaultsToDisabledWhenNeverSet() {
        XCTAssertFalse(GPURenderPolicy.shouldUseGPU(stored: nil))
    }

    func testRespectsExplicitOptOut() {
        XCTAssertFalse(GPURenderPolicy.shouldUseGPU(stored: false))
    }

    func testRespectsExplicitOptIn() {
        XCTAssertTrue(GPURenderPolicy.shouldUseGPU(stored: true))
    }

    /// A foreign (non-Bool) value must not be coerced into "on" — falling back
    /// to the always-available CoreGraphics path is the safe reading.
    func testUnexpectedStoredTypeFallsBackToCPU() {
        XCTAssertFalse(GPURenderPolicy.shouldUseGPU(stored: "yes"))
        XCTAssertFalse(GPURenderPolicy.shouldUseGPU(stored: 1))
    }

    // MARK: - shouldAttempt

    func testAttemptsWhenEnabledAndNotPreviouslyFailed() {
        XCTAssertTrue(GPURenderPolicy.shouldAttempt(userEnabled: true, previouslyFailed: false))
    }

    /// Once Metal setup has thrown, retrying on every spawn would pay the
    /// failing setup cost repeatedly.
    func testDoesNotRetryAfterFailure() {
        XCTAssertFalse(GPURenderPolicy.shouldAttempt(userEnabled: true, previouslyFailed: true))
    }

    func testDoesNotAttemptWhenDisabled() {
        XCTAssertFalse(GPURenderPolicy.shouldAttempt(userEnabled: false, previouslyFailed: false))
        XCTAssertFalse(GPURenderPolicy.shouldAttempt(userEnabled: false, previouslyFailed: true))
    }
}
