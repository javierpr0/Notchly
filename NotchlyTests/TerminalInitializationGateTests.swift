import XCTest

@MainActor
final class TerminalInitializationGateTests: XCTestCase {
    func testShortPromptRevealsWithoutWaitingForMorePTYFragments() async {
        let gate = TerminalInitializationGate()
        let revealed = expectation(description: "short prompt visible")
        gate.begin { hadOutput in
            XCTAssertTrue(hadOutput)
            revealed.fulfill()
        }
        gate.receivedOutput(byteCount: 2)
        await fulfillment(of: [revealed], timeout: 1)
    }

    func testBurstPreservesImmediateRevealAndCallsCompletionOnce() async throws {
        let gate = TerminalInitializationGate()
        var results: [Bool] = []
        gate.begin { results.append($0) }
        for _ in 0..<4 { gate.receivedOutput(byteCount: 1) }
        XCTAssertEqual(results, [true])
        gate.receivedOutput(byteCount: 1)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(results, [true])
    }

    func testEmptyReadsDoNotRevealSilentProcess() async throws {
        let gate = TerminalInitializationGate()
        var revealed = false
        gate.begin { _ in revealed = true }
        for _ in 0..<10 { gate.receivedOutput(byteCount: 0) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(revealed)
        gate.cancel()
    }

    func testWarmClaimDoesNotReusePreviousOutputOrPendingTimer() async throws {
        let gate = TerminalInitializationGate()
        var oldReveals = 0
        var newReveals = 0
        gate.begin { _ in oldReveals += 1 }
        gate.receivedOutput(byteCount: 10)
        gate.begin { _ in newReveals += 1 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(oldReveals, 0)
        XCTAssertEqual(newReveals, 0)
        gate.receivedOutput(byteCount: 2)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(oldReveals, 0)
        XCTAssertEqual(newReveals, 1)
    }

    func testCancellationDiscardsPendingReveal() async throws {
        let gate = TerminalInitializationGate()
        var revealed = false
        gate.begin { _ in revealed = true }
        gate.receivedOutput(byteCount: 2)
        gate.cancel()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(revealed)
    }

    func testSilentProcessStillHasBoundedFallback() async {
        let gate = TerminalInitializationGate()
        let fallback = expectation(description: "silent process fallback")
        gate.begin { hadOutput in
            XCTAssertFalse(hadOutput)
            fallback.fulfill()
        }
        await fulfillment(of: [fallback], timeout: 3)
    }

    func testTimersDoNotRetainGateOrInvokeReleasedOwner() async throws {
        var gate: TerminalInitializationGate? = TerminalInitializationGate()
        weak var weakGate = gate
        var revealed = false
        gate?.begin { _ in revealed = true }
        gate?.receivedOutput(byteCount: 2)
        gate = nil
        XCTAssertNil(weakGate)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(revealed)
    }
}
