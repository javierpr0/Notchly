import XCTest

// Pure queue tests exercise the transport policy; durability is tested below with real files.
extension AgentTaskQueue {
    @discardableResult
    mutating func submitForTesting(to endpoint: AgentQueueEndpoint, send: (String) -> Bool) -> QueuedAgentTask? {
        var session = TerminalSession(projectName: "policy fixture")
        session.splitRoot = .pane(id: endpoint.paneId, workingDirectory: "/tmp")
        session.taskQueue = self
        guard let intent = session.prepareQueuedDelivery(to: endpoint) else { return nil }
        let sent = session.finishQueuedDelivery(intent, persisted: true, to: endpoint, send: send)
        self = session.taskQueue
        return sent ? tasks.first { $0.id == intent.task.id } : nil
    }
}

@MainActor
final class AgentDeliveryPersistenceTests: XCTestCase {
    private func fixture() -> (TerminalSession, AgentQueueEndpoint) {
        var session = TerminalSession(projectName: "delivery fixture")
        let endpoint = readyAgentEndpoint(paneId: session.focusedPaneId)
        session.taskQueue.enqueue("first prompt", forPane: endpoint.paneId)
        session.taskQueue.enqueue("second prompt", forPane: endpoint.paneId)
        return (session, endpoint)
    }

    private func file() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("notchly-delivery-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("sessions.json")
    }

    private func snapshot(_ session: TerminalSession) -> SessionPersistence.Store {
        SessionPersistence.Store(sessions: [PersistedSession(from: session)], activeSessionId: session.id)
    }

    func testIntentWrittenBeforeTransportAndCrashAfterSendDoesNotReplay() async throws {
        var (session, endpoint) = fixture()
        let file = try file()
        let store = SessionFileStore(url: file, legacyDefaults: nil)
        try SessionPersistence.save(snapshot(session).sessions, activeSessionId: session.id, to: file)
        let intent = try XCTUnwrap(session.prepareQueuedDelivery(to: endpoint))
        XCTAssertEqual(session.taskQueue.runningTask?.deliveryPhase, .preparing)
        let saved = expectation(description: "intent committed")
        store.saveDurably(snapshot(session)) { result in
            if case .failure(let error) = result { XCTFail("\(error)") }
            saved.fulfill()
        }
        await fulfillment(of: [saved], timeout: 3)
        var sends = 0
        XCTAssertTrue(session.finishQueuedDelivery(intent, persisted: true, to: endpoint) { _ in
            guard let disk = try? SessionPersistence.load(from: file)?.sessions.first?.taskQueue else {
                XCTFail("intent missing at transport boundary"); return false
            }
            XCTAssertEqual(disk.runningTask?.id, intent.task.id)
            XCTAssertEqual(disk.runningTask?.deliveryPhase, .preparing)
            sends += 1
            return true
        })
        // Omit the post-send save to model a crash in the former debounce window.
        var restored = TerminalSession(persisted: try XCTUnwrap(SessionPersistence.load(from: file)?.sessions.first))
        XCTAssertNil(restored.taskQueue.runningTask)
        XCTAssertEqual(restored.taskQueue.retryPrompt(for: intent.task.id), intent.task.prompt)
        XCTAssertEqual(restored.taskQueue.pendingCount, 1)
        let next = try XCTUnwrap(restored.prepareQueuedDelivery(to: readyAgentEndpoint(paneId: endpoint.paneId)))
        XCTAssertNotEqual(next.task.id, intent.task.id)
        XCTAssertEqual(next.task.prompt, "second prompt")
        XCTAssertFalse(session.finishQueuedDelivery(intent, persisted: true, to: endpoint) { _ in sends += 1; return true })
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(session.taskQueue.runningTask?.deliveryPhase, .sent)
    }

    func testCrashBeforeOrAfterIntentNeverReplaysAnAttemptedDelivery() throws {
        for transmitted in [false, true] {
            var (session, endpoint) = fixture()
            let file = try file()
            let intent = try XCTUnwrap(session.prepareQueuedDelivery(to: endpoint))
            try SessionPersistence.save(snapshot(session).sessions, activeSessionId: session.id, to: file)
            if transmitted { XCTAssertTrue(session.finishQueuedDelivery(intent, persisted: true, to: endpoint) { _ in true }) }
            let restored = TerminalSession(persisted: try XCTUnwrap(SessionPersistence.load(from: file)?.sessions.first))
            XCTAssertEqual(restored.taskQueue.retryPrompt(for: intent.task.id), "first prompt")
            XCTAssertFalse(restored.taskQueue.tasks.contains { $0.id == intent.task.id && $0.state == .queued })
        }
        var (notAttempted, endpoint) = fixture()
        let restored = TerminalSession(persisted: PersistedSession(from: notAttempted))
        XCTAssertEqual(restored.taskQueue.pendingCount, 2)
        XCTAssertNotNil(notAttempted.prepareQueuedDelivery(to: endpoint))
    }

    func testUncommittedFailureOrStaleContextNeverCallsTransport() throws {
        for reason in 0..<8 {
            var (session, endpoint) = fixture()
            let intent = try XCTUnwrap(session.prepareQueuedDelivery(to: endpoint))
            var target: AgentQueueEndpoint? = endpoint
            switch reason {
            case 0: break // Failed or unconfirmed persistence.
            case 1: session.generation += 1
            case 2: session.isSleeping = true
            case 3: session.splitRoot = .pane(id: UUID(), workingDirectory: "/tmp")
            case 4: target = readyAgentEndpoint(paneId: endpoint.paneId)
            case 5: target = nil
            case 6: target = AgentQueueEndpoint(paneId: endpoint.paneId, instanceId: endpoint.instanceId,
                                                phase: .working, snapshot: endpoint.snapshot)
            default: _ = session.taskQueue.cancelRunning()
            }
            XCTAssertFalse(session.finishQueuedDelivery(intent, persisted: reason != 0, to: target) { _ in
                XCTFail("stale/uncommitted delivery \(reason)"); return true
            })
            XCTAssertNil(session.taskQueue.runningTask)
            XCTAssertEqual(session.taskQueue.retryPrompt(for: intent.task.id), intent.task.prompt)
            XCTAssertEqual(session.taskQueue.pendingCount, 1)
        }
    }

    func testEveryTransportReadinessGateIsRecheckedAfterPersistence() throws {
        for reason in 0..<6 {
            var (session, endpoint) = fixture()
            let intent = try XCTUnwrap(session.prepareQueuedDelivery(to: endpoint))
            var changed = endpoint.snapshot
            switch reason {
            case 0: changed.processVerified = false
            case 1: changed.processRunning = false
            case 2: changed.bracketedPaste = false
            case 3: changed.emptyPrompt = false
            case 4: changed.working = true
            default: changed.waiting = true
            }
            let late = AgentQueueEndpoint(paneId: endpoint.paneId, instanceId: endpoint.instanceId,
                                          phase: .ready, snapshot: changed)
            XCTAssertFalse(session.finishQueuedDelivery(intent, persisted: true, to: late) { _ in
                XCTFail("post-save gate \(reason) bypassed"); return true
            })
            XCTAssertEqual(session.taskQueue.retryPrompt(for: intent.task.id), intent.task.prompt)
        }
    }

    func testCompletionCannotFinishAnIntentStillWaitingForDisk() throws {
        var (session, endpoint) = fixture()
        let intent = try XCTUnwrap(session.prepareQueuedDelivery(to: endpoint))
        XCTAssertNil(session.taskQueue.finishRunning(paneId: endpoint.paneId, instanceId: endpoint.instanceId))
        XCTAssertNil(session.prepareQueuedDelivery(to: endpoint))
        XCTAssertTrue(session.finishQueuedDelivery(intent, persisted: true, to: endpoint) { _ in true })
        XCTAssertNotNil(session.taskQueue.finishRunning(paneId: endpoint.paneId, instanceId: endpoint.instanceId))
    }

    func testFailedTransportBecomesUncertainAndManualDraftDoesNotEnqueue() throws {
        var (session, endpoint) = fixture()
        let intent = try XCTUnwrap(session.prepareQueuedDelivery(to: endpoint))
        XCTAssertFalse(session.finishQueuedDelivery(intent, persisted: true, to: endpoint) { _ in false })
        let before = session.taskQueue
        XCTAssertEqual(session.taskQueue.retryPrompt(for: intent.task.id), intent.task.prompt)
        XCTAssertEqual(session.taskQueue, before)
        XCTAssertNil(session.taskQueue.enqueue(intent.task.prompt, forPane: endpoint.paneId))
        XCTAssertNotEqual(session.taskQueue.tasks.last?.id, intent.task.id)
    }

    func testOldCallbackDoesNotCancelAReplacementTaskOrAnotherSession() throws {
        var (session, endpoint) = fixture()
        let old = try XCTUnwrap(session.prepareQueuedDelivery(to: endpoint))
        _ = session.taskQueue.cancelRunning()
        let next = try XCTUnwrap(session.prepareQueuedDelivery(to: endpoint))
        XCTAssertFalse(session.finishQueuedDelivery(old, persisted: true, to: endpoint) { _ in XCTFail(); return true })
        XCTAssertEqual(session.taskQueue.runningTask?.id, next.task.id)
        var (other, otherEndpoint) = fixture()
        let otherIntent = try XCTUnwrap(other.prepareQueuedDelivery(to: otherEndpoint))
        XCTAssertFalse(other.finishQueuedDelivery(old, persisted: true, to: otherEndpoint) { _ in XCTFail(); return true })
        XCTAssertEqual(other.taskQueue.runningTask?.id, otherIntent.task.id)
    }

    func testDurableIntentFailureLeavesOriginalFileAndReportsFailure() async throws {
        var (session, endpoint) = fixture()
        let file = try file()
        try SessionPersistence.save(snapshot(session).sessions, activeSessionId: session.id, to: file)
        let original = try Data(contentsOf: file)
        let store = SessionFileStore(url: file, legacyDefaults: nil, writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        let intent = try XCTUnwrap(session.prepareQueuedDelivery(to: endpoint))
        let failed = expectation(description: "failure confirmed")
        store.saveDurably(snapshot(session)) { result in
            if case .success = result { XCTFail("false durable acknowledgment") }
            failed.fulfill()
        }
        await fulfillment(of: [failed], timeout: 3)
        XCTAssertFalse(session.finishQueuedDelivery(intent, persisted: false, to: endpoint) { _ in XCTFail(); return true })
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testDurableBarrierCannotBeOverwrittenByOlderCoalescedSnapshot() async throws {
        var (session, endpoint) = fixture()
        let file = try file()
        let entered = expectation(description: "old writer blocked")
        let gate = DispatchSemaphore(value: 0)
        var writes: [String] = []
        let store = SessionFileStore(url: file, legacyDefaults: nil, writer: { snapshot, url in
            XCTAssertFalse(Thread.isMainThread)
            let name = snapshot.sessions[0].projectName
            writes.append(name)
            if writes.count == 1 {
                entered.fulfill()
                XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
            }
            try SessionPersistence.save(snapshot.sessions, activeSessionId: snapshot.activeSessionId, to: url)
        })
        store.save(snapshot(session)) { _ in }
        await fulfillment(of: [entered], timeout: 2)
        session.projectName = "obsolete queued snapshot"
        for _ in 0..<10000 { store.save(snapshot(session)) { _ in } }
        _ = try XCTUnwrap(session.prepareQueuedDelivery(to: endpoint))
        session.projectName = "durable intent"
        let saved = expectation(description: "intent saved exactly once")
        store.saveDurably(snapshot(session)) { result in
            if case .failure(let error) = result { XCTFail("\(error)") }
            saved.fulfill()
        }
        session.projectName = "later snapshot"
        let later = expectation(description: "later saved")
        store.save(snapshot(session)) { result in
            if case .failure(let error) = result { XCTFail("\(error)") }
            later.fulfill()
        }
        XCTAssertTrue(Thread.isMainThread)
        gate.signal()
        await fulfillment(of: [saved, later], timeout: 5, enforceOrder: true)
        store.flushSync()
        XCTAssertEqual(writes, ["delivery fixture", "durable intent", "later snapshot"])
        let disk = try XCTUnwrap(SessionPersistence.load(from: file)?.sessions.first)
        XCTAssertEqual(disk.projectName, "later snapshot")
        XCTAssertEqual(disk.taskQueue?.runningTask?.deliveryPhase, .preparing)
    }
    func testBulkCancellationKeepsTheUncertainPromptWithOneHundredPendingTasks() throws {
        var (session, endpoint) = fixture()
        let intent = try XCTUnwrap(session.prepareQueuedDelivery(to: endpoint))
        for i in 1..<100 { session.taskQueue.enqueue("pending \(i)", forPane: endpoint.paneId) }
        XCTAssertEqual(session.taskQueue.pendingCount, 100)
        session.taskQueue.cancelTasks(forPane: endpoint.paneId)
        XCTAssertEqual(session.taskQueue.tasks.count, 100)
        XCTAssertEqual(session.taskQueue.retryPrompt(for: intent.task.id), intent.task.prompt)
        XCTAssertEqual(session.taskQueue.tasks.last?.id, intent.task.id)
    }

    func testEveryDurableWriteHasItsOwnAcknowledgmentInOrder() async throws {
        var (session, endpoint) = fixture()
        let file = try file()
        let entered = expectation(description: "blocked durable write")
        let first = expectation(description: "first acknowledgment")
        let second = expectation(description: "second acknowledgment")
        let gate = DispatchSemaphore(value: 0)
        var writes: [String] = []
        let store = SessionFileStore(url: file, legacyDefaults: nil, writer: { snapshot, url in
            writes.append(snapshot.sessions[0].projectName)
            if writes.count == 1 {
                entered.fulfill()
                XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
            }
            try SessionPersistence.save(snapshot.sessions, activeSessionId: snapshot.activeSessionId, to: url)
        })
        _ = try XCTUnwrap(session.prepareQueuedDelivery(to: endpoint))
        store.saveDurably(snapshot(session)) { _ in first.fulfill() }
        await fulfillment(of: [entered], timeout: 2)
        session.projectName = "second durable intent"
        store.saveDurably(snapshot(session)) { _ in second.fulfill() }
        session.projectName = "last normal snapshot"
        store.save(snapshot(session)) { _ in }
        XCTAssertTrue(Thread.isMainThread)
        gate.signal()
        await fulfillment(of: [first, second], timeout: 5, enforceOrder: true)
        store.flushSync()
        XCTAssertEqual(writes, ["delivery fixture", "second durable intent", "last normal snapshot"])
    }

}
