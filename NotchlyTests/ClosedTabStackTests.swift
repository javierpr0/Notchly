import XCTest

@MainActor
final class ClosedTabStackTests: XCTestCase {
    func testReopenPreservesLayoutButNotIdentityOrQueue() throws {
        var original = TerminalSession(projectName: "fixture", projectPath: "/project", workingDirectory: "/project", started: true,
                                       customCommand: "claude --continue")
        let oldFirst = original.focusedPaneId
        let (layout, second) = original.splitRoot.splitting(oldFirst, direction: .horizontal)
        original.splitRoot = layout.updatingWorkingDirectory(second, to: "/other")
        original.focusedPaneId = second
        let reference = ExternalConversationReference(id: .init(provider: .codex, sessionID: "session_1"), directory: "/other", storageRoot: "/profile")
        original.authorizeConversation(reference, paneId: second)
        _ = original.taskQueue.enqueue("do not replay", forPane: second)
        var stack = ClosedTabStack()
        stack.push(original)
        let reopened = try XCTUnwrap(stack.pop())
        XCTAssertNotEqual(reopened.id, original.id)
        XCTAssertEqual(reopened.projectName, original.projectName)
        XCTAssertEqual(reopened.projectPath, original.projectPath)
        XCTAssertEqual(reopened.splitRoot.allPaneIds.count, 2)
        XCTAssertTrue(Set(reopened.splitRoot.allPaneIds).isDisjoint(with: original.splitRoot.allPaneIds))
        XCTAssertEqual(reopened.splitRoot.workingDirectory(for: reopened.focusedPaneId), "/other")
        XCTAssertEqual(reopened.conversationRefs[reopened.focusedPaneId], reference)
        XCTAssertTrue(reopened.requiresConversationResume(reopened.focusedPaneId))
        XCTAssertTrue(reopened.plainShellOnly)
        XCTAssertNil(reopened.customCommand)
        XCTAssertEqual(reopened.taskQueue.pendingCount, 0)
        XCTAssertTrue(reopened.paneStatuses.isEmpty)
        let decoded = try JSONDecoder().decode(PersistedSession.self, from: JSONEncoder().encode(PersistedSession(from: reopened)))
        XCTAssertTrue(TerminalSession(persisted: decoded).plainShellOnly)
        XCTAssertEqual(stack.count, 0)
    }

    func testStackIsBoundedAndLastInFirstOut() throws {
        var stack = ClosedTabStack(limit: 2)
        for name in ["one", "two", "three"] { stack.push(TerminalSession(projectName: name)) }
        XCTAssertEqual(stack.count, 2)
        XCTAssertEqual(stack.pop()?.projectName, "three")
        XCTAssertEqual(stack.pop()?.projectName, "two")
        XCTAssertNil(stack.pop())
    }
}
