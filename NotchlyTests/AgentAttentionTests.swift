import XCTest

@MainActor
final class AgentAttentionTests: XCTestCase {
    func testAttentionOrdersPanesAndPreservesExactDestination() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        var session = TerminalSession(projectName: "same project", workingDirectory: "/project")
        let first = session.focusedPaneId
        let (tree, second) = session.splitRoot.splitting(first, direction: .horizontal)
        session.splitRoot = tree.updatingWorkingDirectory(second, to: "/project/sub")
        session.paneOwners[first] = .agent(.claude, .init(pid: 1, executable: "/bin/claude"))
        session.paneOwners[second] = .agent(.codex, .init(pid: 2, executable: "/bin/codex"))
        session.paneStatuses[first] = .working
        session.paneStatuses[second] = .waitingForInput
        session.paneStatusChangedAt[first] = now.addingTimeInterval(-20)
        session.paneStatusChangedAt[second] = now.addingTimeInterval(-5)
        var completed = TerminalSession(projectName: "same project")
        let third = completed.focusedPaneId
        completed.paneOwners[third] = .agent(.openCode, .init(pid: 3, executable: "/bin/opencode"))
        completed.paneStatuses[third] = .taskCompleted
        completed.paneLastEvent[third] = "Done"
        var unknown = TerminalSession(projectName: "unknown")
        unknown.paneOwners[unknown.focusedPaneId] = .unknown
        var sleeping = completed
        sleeping.isSleeping = true
        let rows = AgentAttentionEntry.collect(from: [completed, session, unknown, sleeping])
        XCTAssertEqual(rows.map(\.status), [.waitingForInput, .working, .taskCompleted, .unknown])
        XCTAssertEqual(rows[0].id, second)
        XCTAssertEqual(rows[0].sessionId, session.id)
        XCTAssertEqual(rows[0].directory, "/project/sub")
        XCTAssertEqual(rows[0].provider, .codex)
        XCTAssertEqual(rows[0].elapsed(at: now), 5)
        XCTAssertEqual(rows[1].elapsed(at: now), 20)
        XCTAssertEqual(rows[2].lastEvent, "Done")
        XCTAssertNil(rows[3].provider)
    }

    func testCompletedRemainsUntilAcknowledgedAndDeadPaneRemoved() {
        var session = TerminalSession(projectName: "fixture")
        let pane = session.focusedPaneId
        session.paneOwners[pane] = .agent(.hermes, .init(pid: 5, executable: "/bin/hermes"))
        session.paneStatuses[pane] = .taskCompleted
        XCTAssertEqual(AgentAttentionEntry.collect(from: [session]).first?.status, .taskCompleted)
        let visit = Date()
        session.acknowledgeCompletions(at: visit)
        XCTAssertEqual(AgentAttentionEntry.collect(from: [session]).first?.status, .idle)
        XCTAssertEqual(session.paneStatusChangedAt[pane], visit)
        session.clearPaneActivity(pane)
        XCTAssertTrue(AgentAttentionEntry.collect(from: [session]).isEmpty)
        XCTAssertTrue(session.paneStatusChangedAt.isEmpty)
    }
}
