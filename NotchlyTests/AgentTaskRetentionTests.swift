import XCTest

@MainActor
final class AgentTaskRetentionTests: XCTestCase {
    private func decode(_ tasks: [QueuedAgentTask]) throws -> AgentTaskQueue {
        struct LegacyQueue: Encodable { let tasks: [QueuedAgentTask] }
        return try JSONDecoder().decode(AgentTaskQueue.self, from: JSONEncoder().encode(LegacyQueue(tasks: tasks)))
    }

    func testPendingLimitRejectsWithoutChangingQueueOrFIFO() {
        let endpoint = readyAgentEndpoint()
        var queue = AgentTaskQueue()
        for i in 0..<100 { XCTAssertNil(queue.enqueue("prompt \(i)", forPane: endpoint.paneId)) }
        let before = queue
        XCTAssertEqual(queue.enqueue("rejected", forPane: endpoint.paneId), .pendingLimit)
        XCTAssertEqual(queue, before)
        XCTAssertEqual(queue.submitForTesting(to: endpoint) { _ in true }?.prompt, "prompt 0")
        XCTAssertNil(queue.enqueue("next", forPane: endpoint.paneId))
        XCTAssertEqual(queue.pendingCount, 100)
        XCTAssertNil(queue.submitForTesting(to: endpoint) { _ in XCTFail("second running task"); return true })
    }

    func testUTF8LimitAndSanitizingDoNotTruncatePrompts() {
        var queue = AgentTaskQueue()
        let boundary = String(repeating: "é", count: 32768)
        XCTAssertNil(queue.enqueue(boundary))
        XCTAssertEqual(queue.tasks.first?.prompt, boundary)
        let before = queue
        XCTAssertEqual(queue.enqueue(boundary + "a"), .promptTooLarge)
        XCTAssertEqual(queue.enqueue(String(repeating: "\u{1b}", count: 65537)), .promptTooLarge)
        XCTAssertEqual(queue.enqueue("\u{1b}\r \n"), .emptyPrompt)
        XCTAssertEqual(queue, before)
    }

    func testByteBudgetPreservesActiveTasksAndRejectsAtomically() {
        var queue = AgentTaskQueue()
        let prompt = String(repeating: "a", count: 65536)
        for _ in 0..<64 { XCTAssertNil(queue.enqueue(prompt)) }
        XCTAssertEqual(queue.totalPromptBytes, 4 * 1024 * 1024)
        let before = queue
        XCTAssertEqual(queue.enqueue("x"), .textLimit)
        XCTAssertEqual(queue, before)
    }

    func testFinishedHistoryEvictedBeforeLiveTasksForBytePressure() {
        let endpoint = readyAgentEndpoint()
        var queue = AgentTaskQueue()
        let prompt = String(repeating: "a", count: 65536)
        for _ in 0..<64 { queue.enqueue(prompt, forPane: endpoint.paneId) }
        let oldest = queue.submitForTesting(to: endpoint) { _ in true }!
        _ = queue.finishRunning(paneId: endpoint.paneId, instanceId: endpoint.instanceId)
        let active = queue.tasks.filter { $0.state == .queued }.map(\.id)
        XCTAssertNil(queue.enqueue("replacement", forPane: endpoint.paneId))
        XCTAssertFalse(queue.tasks.contains { $0.id == oldest.id })
        XCTAssertEqual(Array(queue.tasks.prefix(63)).map(\.id), active)
        XCTAssertLessThanOrEqual(queue.totalPromptBytes, 4 * 1024 * 1024)
    }

    func testTenThousandCompletionsKeepOnlyLatestHundred() {
        let endpoint = readyAgentEndpoint()
        var queue = AgentTaskQueue()
        for i in 0..<10000 {
            XCTAssertNil(queue.enqueue("prompt \(i)", forPane: endpoint.paneId))
            XCTAssertNotNil(queue.submitForTesting(to: endpoint) { _ in true })
            XCTAssertNotNil(queue.finishRunning(paneId: endpoint.paneId, instanceId: endpoint.instanceId))
        }
        XCTAssertEqual(queue.tasks.count, 100)
        XCTAssertEqual(queue.tasks.first?.prompt, "prompt 9900")
        XCTAssertEqual(queue.tasks.last?.prompt, "prompt 9999")
    }

    func testCancellationAndRestartAlsoPruneHistory() throws {
        let pane = UUID()
        var queue = try decode((0..<100).map { QueuedAgentTask(prompt: "old \($0)", state: .completed) })
        for i in 0..<100 { queue.enqueue("cancel \(i)", forPane: pane) }
        queue.cancelTasks(forPane: pane)
        XCTAssertEqual(queue.tasks.count, 100)
        XCTAssertTrue(queue.tasks.allSatisfy { $0.state == .cancelled && $0.prompt.hasPrefix("cancel") })
        let endpoint = readyAgentEndpoint(paneId: pane)
        queue.enqueue("running", forPane: pane)
        _ = queue.submitForTesting(to: endpoint) { _ in true }
        queue.recoverAfterRestart()
        XCTAssertEqual(queue.tasks.count, 100)
        XCTAssertEqual(queue.tasks.last?.prompt, "running")
        XCTAssertNil(queue.runningTask)
    }

    func testNewlyFinishedOlderTaskIsRetainedAheadOfOlderHistory() throws {
        let endpoint = readyAgentEndpoint()
        var queue = AgentTaskQueue()
        queue.enqueue("running", forPane: endpoint.paneId)
        let running = queue.submitForTesting(to: endpoint) { _ in true }!
        let history = (0..<100).map { QueuedAgentTask(prompt: "old \($0)", state: .completed) }
        queue = try decode([running] + history)
        _ = queue.finishRunning(paneId: endpoint.paneId, instanceId: endpoint.instanceId)
        XCTAssertEqual(queue.tasks.count, 100)
        XCTAssertEqual(queue.tasks.last?.id, running.id)
        XCTAssertFalse(queue.tasks.contains { $0.id == history.first?.id })
    }

    func testRestartPruningRequestsBackupEvenWhenDecodedQueueFits() throws {
        let pending = (0..<100).map { QueuedAgentTask(prompt: "unbound \($0)") }
        let history = (0..<100).map { QueuedAgentTask(prompt: "old \($0)", state: .completed) }
        var queue = try decode(pending + history)
        XCTAssertFalse(queue.wasNormalized)
        XCTAssertTrue(queue.needsRecoveryBackup)
        queue.recoverAfterRestart()
        XCTAssertEqual(queue.tasks.count, 100)
        XCTAssertTrue(queue.tasks.allSatisfy { $0.prompt.hasPrefix("unbound") })
    }

    func testLegacyDecodePrioritizesRunningAndFIFOThenNewestHistory() throws {
        let pane = UUID()
        let pending = (0..<1000).map { QueuedAgentTask(prompt: "pending \($0)", paneId: pane) }
        let running = QueuedAgentTask(prompt: "running", state: .running, paneId: pane)
        let history = (0..<1000).map { QueuedAgentTask(prompt: "finished \($0)", state: .completed) }
        let queue = try decode(pending + [running, running] + history)
        XCTAssertTrue(queue.wasNormalized)
        XCTAssertEqual(queue.pendingCount, 100)
        XCTAssertEqual(queue.runningTask?.id, running.id)
        XCTAssertEqual(queue.tasks.filter { $0.state == .queued }.map(\.id), pending.prefix(100).map(\.id))
        XCTAssertEqual(queue.tasks.filter { $0.state == .completed }.map(\.id), history.suffix(100).map(\.id))
        let roundTrip = try JSONDecoder().decode(AgentTaskQueue.self, from: JSONEncoder().encode(queue))
        XCTAssertFalse(roundTrip.wasNormalized)
        XCTAssertEqual(roundTrip.tasks, queue.tasks)
    }

    func testLegacyDecodeBoundsBytesRejectsOversizeAndKeepsOneRunning() throws {
        let prompt = String(repeating: "a", count: 65536)
        let pending = (0..<100).map { _ in QueuedAgentTask(prompt: prompt, paneId: UUID()) }
        let running = QueuedAgentTask(prompt: prompt, state: .running)
        let invalid = QueuedAgentTask(prompt: prompt + "a")
        let queue = try decode(pending + [running, QueuedAgentTask(prompt: "second", state: .running), invalid])
        XCTAssertTrue(queue.wasNormalized)
        XCTAssertEqual(queue.runningTask?.id, running.id)
        XCTAssertEqual(queue.pendingCount, 63)
        XCTAssertEqual(queue.totalPromptBytes, 4 * 1024 * 1024)
        XCTAssertEqual(queue.tasks.filter { $0.state == .queued }.map(\.id), pending.prefix(63).map(\.id))
        XCTAssertFalse(queue.tasks.contains { $0.id == invalid.id })
    }
}
