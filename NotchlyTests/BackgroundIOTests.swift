import Foundation
import XCTest
import Darwin

private nonisolated final class QueryLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String]] = []
    func append(_ arguments: [String]) {
        lock.lock()
        recorded.append(arguments)
        lock.unlock()
    }
    var values: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
    var count: Int { values.count }
}

@MainActor
final class BackgroundIOTests: XCTestCase {
    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testCheckpointQueriesStayConstantForSharedRepositoryAndNestedDirectories() throws {
        let root = try temporary()
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        for size in [1, 10, 50] {
            let calls = QueryLog()
            let manager = CheckpointManager(gitCommand: { args, _, _ in
                calls.append(args)
                return args.first == "rev-parse" ? ".git" : "refs/Notchy-snapshots/project/2026-10-14_12-00-00 abcdef0"
            })
            let projects = (0..<size).map { CheckpointProject(id: UUID(), name: "project", directory: root.appendingPathComponent("nested/\($0)").path) }
            for project in projects {
                try FileManager.default.createDirectory(atPath: project.directory, withIntermediateDirectories: true)
            }
            let snapshot = manager.availability(for: projects)
            XCTAssertEqual(calls.count, 2, "process count must not grow with sessions")
            XCTAssertEqual(snapshot.count, size)
            XCTAssertTrue(snapshot.values.allSatisfy { $0.isRepository && $0.latest?.commitHash == "abcdef0" })
            XCTAssertTrue(calls.values.allSatisfy { ["rev-parse", "for-each-ref"].contains($0.first ?? "") })
        }
    }

    func testCheckpointSnapshotDoesNotLeakNamesOrReadFailedRepositories() {
        let calls = QueryLog()
        let manager = CheckpointManager(gitCommand: { args, _, _ in
            calls.append(args)
            return args.first == "rev-parse" ? ".git" : "refs/Notchy-snapshots/other/2026-10-14_12-00-00 abcdef0"
        })
        let project = CheckpointProject(id: UUID(), name: "wanted", directory: "/fixture")
        let snapshot = manager.availability(for: [project], repositoryHint: { _ in "/fixture" })
        XCTAssertNil(snapshot[project.id]?.latest)
        XCTAssertEqual(calls.count, 2)
        let failed = CheckpointManager(gitCommand: { _, _, _ in throw CheckpointError.notAGitRepo })
        XCTAssertEqual(failed.availability(for: [project])[project.id]?.isRepository, false)
    }

    func testCheckpointGroupsKeepDifferentRepositoriesIsolated() throws {
        let first = try temporary(), second = try temporary()
        for root in [first, second] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        }
        let calls = QueryLog()
        let manager = CheckpointManager(gitCommand: { args, directory, _ in
            calls.append(args)
            if args.first == "rev-parse" { return ".git" }
            return "refs/Notchy-snapshots/project/2026-10-14_12-00-00 " + (directory == first.appendingPathComponent(".git").path ? "aaaaaaa" : "bbbbbbb")
        })
        let projects = [CheckpointProject(id: UUID(), name: "project", directory: first.path),
                        CheckpointProject(id: UUID(), name: "project", directory: second.path)]
        let result = manager.availability(for: projects)
        XCTAssertEqual(calls.count, 4)
        XCTAssertEqual(result[projects[0].id]?.latest?.commitHash, "aaaaaaa")
        XCTAssertEqual(result[projects[1].id]?.latest?.commitHash, "bbbbbbb")
    }

    func testWorktreesShareOneCheckpointQueryForTheirCommonRepository() throws {
        let root = try temporary()
        let common = root.appendingPathComponent("repo/.git")
        var projects: [CheckpointProject] = []
        for index in 0..<50 {
            let gitDirectory = common.appendingPathComponent("worktrees/wt-\(index)")
            try FileManager.default.createDirectory(at: gitDirectory, withIntermediateDirectories: true)
            try Data("../..\n".utf8).write(to: gitDirectory.appendingPathComponent("commondir"))
            let worktree = root.appendingPathComponent("wt-\(index)")
            try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
            try Data("gitdir: \(gitDirectory.path)\n".utf8).write(to: worktree.appendingPathComponent(".git"))
            projects.append(CheckpointProject(id: UUID(), name: "project", directory: worktree.path))
        }
        let calls = QueryLog()
        let manager = CheckpointManager(gitCommand: { args, directory, _ in
            calls.append(args)
            XCTAssertEqual(directory, common.path)
            return args.first == "rev-parse" ? ".git" : "refs/Notchy-snapshots/project/2026-10-14_12-00-00 abcdef0"
        })
        let snapshot = manager.availability(for: projects)
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(snapshot.count, 50)
        XCTAssertTrue(snapshot.values.allSatisfy { $0.latest != nil })
    }

    func testConfigReaderRejectsOversizedFIFOAndSymlinkFiles() throws {
        let root = try temporary()
        let file = root.appendingPathComponent(".notchy.json")
        try Data(#"{"command":"claude"}"#.utf8).write(to: file)
        XCTAssertEqual(ProjectConfig.loadRaw(from: root.path)?.command, "claude")
        try Data(repeating: 65, count: 65 * 1024).write(to: file)
        XCTAssertNil(ProjectConfig.loadRaw(from: root.path))
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(mkfifo(file.path, 0o600), 0)
        XCTAssertNil(ProjectConfig.loadRaw(from: root.path))
        try FileManager.default.removeItem(at: file)
        let target = root.appendingPathComponent("target")
        try Data(#"{"command":"claude"}"#.utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        XCTAssertNil(ProjectConfig.loadRaw(from: root.path))
    }

    func testCancelledConfigInspectionCannotRequestTrust() async throws {
        let root = try temporary()
        try Data(#"{"command":"claude"}"#.utf8).write(to: root.appendingPathComponent(".notchy.json"))
        let config = await ProjectTrustStore.loadTrustedConfig(from: root.path, isCurrent: { false })
        XCTAssertNil(config)
    }

    func testDirectoryValidationCoalescesTenThousandUpdatesAndRejectsStaleResults() throws {
        var gate = DirectoryUpdateGate()
        gate.enqueue("file:///first")
        let first = try XCTUnwrap(gate.begin())
        for index in 0..<10_000 {
            gate.enqueue("file:///latest/\(index)")
            XCTAssertNil(gate.begin(), "only one filesystem lookup may be in flight")
        }
        XCTAssertFalse(gate.finish(first.id))
        let latest = try XCTUnwrap(gate.begin())
        XCTAssertEqual(latest.raw, "file:///latest/9999")
        XCTAssertFalse(gate.finish(first.id), "old callback must not clear a newer lookup")
        XCTAssertTrue(gate.hasPending)
        XCTAssertTrue(gate.finish(latest.id))
        XCTAssertFalse(gate.hasPending)
        gate.enqueue(String(repeating: "x", count: 16_385))
        XCTAssertNil(gate.begin())
    }

    func testSessionWritesStayOffMainAndCoalesceToTheLatestSnapshot() async throws {
        let root = try temporary()
        let file = root.appendingPathComponent("sessions.json")
        let entered = expectation(description: "first write")
        let gate = DispatchSemaphore(value: 0)
        var writes = 0
        let store = SessionFileStore(url: file, legacyDefaults: nil, writer: { snapshot, url in
            XCTAssertFalse(Thread.isMainThread)
            writes += 1
            if writes == 1 {
                entered.fulfill()
                XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
            }
            try SessionPersistence.save(snapshot.sessions, activeSessionId: snapshot.activeSessionId, to: url)
        })
        let original = PersistedSession(from: TerminalSession(projectName: "original"))
        store.save(SessionPersistence.Store(sessions: [original], activeSessionId: original.id)) { _ in }
        await fulfillment(of: [entered], timeout: 2)
        var latest = original
        for index in 0..<10_000 {
            latest = PersistedSession(from: TerminalSession(projectName: "latest \(index)"))
            store.save(SessionPersistence.Store(sessions: [latest], activeSessionId: latest.id)) { _ in }
        }
        XCTAssertTrue(Thread.isMainThread)
        gate.signal()
        store.flushSync()
        XCTAssertEqual(writes, 2)
        let loaded = try (await store.load()).get()
        XCTAssertEqual(loaded?.sessions.first?.projectName, "latest 9999")
    }

    func testBackgroundSessionStorePreservesIncompatibleVersionAndReportsSaveFailure() async throws {
        let root = try temporary()
        let file = root.appendingPathComponent("sessions.json")
        let bytes = Data(#"{"version":999,"sessions":[]}"#.utf8)
        try bytes.write(to: file)
        let store = SessionFileStore(url: file, legacyDefaults: nil)
        switch await store.load() {
        case .failure(let error):
            guard case .unsupportedVersion(let version)? = error as? SessionPersistenceError else { return XCTFail("unexpected load failure") }
            XCTAssertEqual(version, 999)
        case .success: XCTFail("future version accepted")
        }
        let saved = expectation(description: "failed write")
        store.save(SessionPersistence.Store(sessions: [], activeSessionId: nil)) { result in
            if case .success = result { XCTFail("incompatible store overwritten") }
            saved.fulfill()
        }
        await fulfillment(of: [saved], timeout: 2)
        store.flushSync()
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }
}
