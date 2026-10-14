import XCTest

nonisolated private final class GitFixture: @unchecked Sendable {
    struct Call {
        let arguments: [String]
        let directory: String
        let environment: [String: String]?
    }
    private let lock = NSLock()
    private var recorded: [Call] = []
    let root: String
    let listing: String
    let failRemoval: Bool

    init(root: String, listing: String = "", failRemoval: Bool = false) {
        self.root = root
        self.listing = listing
        self.failRemoval = failRemoval
    }

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func run(_ arguments: [String], _ directory: String, _ environment: [String: String]?) throws -> String {
        lock.lock()
        recorded.append(Call(arguments: arguments, directory: directory, environment: environment))
        lock.unlock()
        if arguments == ["rev-parse", "--show-toplevel"] { return root }
        if arguments == ["rev-parse", "--git-dir"] { return ".git" }
        if arguments == ["worktree", "list", "--porcelain", "-z"] { return listing }
        if arguments.starts(with: ["worktree", "remove"]), failRemoval {
            throw NSError(domain: "fixture", code: 1)
        }
        if arguments == ["write-tree"] { return String(repeating: "a", count: 40) }
        if arguments.first == "commit-tree" { return String(repeating: "b", count: 40) }
        if arguments.first == "for-each-ref" {
            return "refs/Notchy-snapshots/fixture/2026-10-14_12-00-00 abcdef0"
        }
        return ""
    }
}

@MainActor
final class GitSafetyTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("notchly-git-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directory = directory.resolvingSymlinksInPath()
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private var managedRoot: String { directory.appendingPathComponent("worktrees").path }
    private var repoRoot: String { directory.appendingPathComponent("repo").path }
    private var handle: WorktreeHandle {
        WorktreeHandle(path: managedRoot + "/repo/fixture-abc123", branch: "notchly/fixture-abc123", repoRoot: repoRoot)
    }

    private func listing(for handle: WorktreeHandle, branch: String? = nil) -> String {
        "worktree \(handle.path)\0HEAD \(String(repeating: "a", count: 40))\0branch refs/heads/\(branch ?? handle.branch)\0\0"
    }

    func testCheckpointsStayInProjectDirectoryIncludingNestedProjects() throws {
        for path in [repoRoot, repoRoot + "/packages/nested"] {
            var session = TerminalSession(projectName: "fixture", projectPath: path)
            session.workingDirectory = directory.appendingPathComponent("other-repo").path
            let fixture = GitFixture(root: repoRoot)
            let manager = CheckpointManager(gitCommand: fixture.run)
            try manager.createCheckpoint(projectName: session.projectName, projectDirectory: session.checkpointDirectory!)
            let checkpoints = manager.checkpoints(for: session.projectName, in: session.checkpointDirectory!)
            XCTAssertEqual(checkpoints.count, 1)
            XCTAssertTrue(fixture.calls.allSatisfy { $0.directory == path })
            let staged = try XCTUnwrap(fixture.calls.first { $0.arguments == ["add", "-A"] })
            let index = try XCTUnwrap(staged.environment?["GIT_INDEX_FILE"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: (index as NSString).deletingLastPathComponent))
        }
    }

    func testWorktreeDiscardUsesStablePathAfterWorkingDirectoryChanges() throws {
        var session = TerminalSession(projectName: "fixture", projectPath: handle.path,
                                      worktreeBranch: handle.branch, worktreeRepoRoot: handle.repoRoot)
        session.workingDirectory = managedRoot + "/repo/another-def456"
        let stable = try XCTUnwrap(session.worktreeHandle)
        let fixture = GitFixture(root: repoRoot, listing: listing(for: handle))
        let manager = WorktreeManager(storeRoot: managedRoot, gitCommand: fixture.run)
        try manager.discardWorktree(stable)
        XCTAssertEqual(fixture.calls.suffix(2).map(\.arguments), [
            ["worktree", "remove", "--force", "--", handle.path],
            ["branch", "-D", "--", handle.branch],
        ])
        XCTAssertTrue(fixture.calls.allSatisfy { $0.directory == repoRoot })
    }

    func testRemovalFailureNeverDeletesBranch() {
        let fixture = GitFixture(root: repoRoot, listing: listing(for: handle), failRemoval: true)
        let manager = WorktreeManager(storeRoot: managedRoot, gitCommand: fixture.run)
        XCTAssertThrowsError(try manager.discardWorktree(handle))
        XCTAssertFalse(fixture.calls.contains { $0.arguments.first == "branch" })
    }

    func testUnregisteredWorktreeOrWrongBranchNeverReachesDeletion() {
        for listing in ["", self.listing(for: handle, branch: "notchly/another-def456")] {
            let fixture = GitFixture(root: repoRoot, listing: listing)
            let manager = WorktreeManager(storeRoot: managedRoot, gitCommand: fixture.run)
            XCTAssertThrowsError(try manager.discardWorktree(handle))
            XCTAssertFalse(fixture.calls.contains { $0.arguments.contains("remove") || $0.arguments.first == "branch" })
        }
    }

    func testOtherRepositoryCannotAuthorizeDiscard() {
        let fixture = GitFixture(root: directory.appendingPathComponent("other-repo").path, listing: listing(for: handle))
        let manager = WorktreeManager(storeRoot: managedRoot, gitCommand: fixture.run)
        XCTAssertThrowsError(try manager.discardWorktree(handle))
        XCTAssertEqual(fixture.calls.count, 1)
    }

    func testPathOutsideManagedRootIsRejectedBeforeRunningGit() {
        let invalid = WorktreeHandle(path: managedRoot + "-other/fixture-abc123", branch: handle.branch, repoRoot: repoRoot)
        let fixture = GitFixture(root: repoRoot)
        let manager = WorktreeManager(storeRoot: managedRoot, gitCommand: fixture.run)
        XCTAssertThrowsError(try manager.discardWorktree(invalid))
        XCTAssertTrue(fixture.calls.isEmpty)
    }

    func testSymlinkOutOfManagedRootIsRejectedBeforeRunningGit() throws {
        let outside = directory.appendingPathComponent("outside/fixture-abc123")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let link = URL(fileURLWithPath: handle.path)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let fixture = GitFixture(root: repoRoot)
        let manager = WorktreeManager(storeRoot: managedRoot, gitCommand: fixture.run)
        XCTAssertThrowsError(try manager.discardWorktree(handle))
        XCTAssertTrue(fixture.calls.isEmpty)
    }

    func testWorktreeWithoutStableProjectPathCannotBeDiscarded() {
        let session = TerminalSession(projectName: "fixture", workingDirectory: handle.path,
                                      worktreeBranch: handle.branch, worktreeRepoRoot: handle.repoRoot)
        XCTAssertNil(session.worktreeHandle)
    }

    func testValidationDoesNotSpawnGitPerRegisteredWorktree() throws {
        for count in [1, 50] {
            let otherRecords = (0..<count).map { index in
                let other = WorktreeHandle(path: managedRoot + "/repo/other-\(index)",
                                           branch: "notchly/other-\(index)", repoRoot: repoRoot)
                return listing(for: other)
            }.joined()
            let fixture = GitFixture(root: repoRoot, listing: otherRecords + listing(for: handle))
            let manager = WorktreeManager(storeRoot: managedRoot, gitCommand: fixture.run)
            try manager.discardWorktree(handle)
            XCTAssertEqual(fixture.calls.count, 4)
        }
    }
}
