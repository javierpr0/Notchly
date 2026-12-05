import XCTest

@MainActor
final class SessionPersistenceTests: XCTestCase {

    private var workDir: URL!
    private var fileURL: URL!

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchly-persistence-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        fileURL = workDir.appendingPathComponent("sessions.json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: workDir)
    }

    private func sampleSessions() -> [PersistedSession] {
        [
            PersistedSession(
                id: UUID(), projectName: "alpha", projectPath: "/alpha",
                workingDirectory: "/alpha", splitRoot: nil, focusedPaneId: nil,
                isSleeping: true, notificationsMuted: true,
                customCommand: "claude --resume", worktreeBranch: "feat", worktreeRepoRoot: "/repo",
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            PersistedSession(
                id: UUID(), projectName: "beta", projectPath: nil,
                workingDirectory: "/beta", splitRoot: nil, focusedPaneId: nil,
                isSleeping: nil, notificationsMuted: nil,
                customCommand: nil, worktreeBranch: nil, worktreeRepoRoot: nil,
                createdAt: nil
            ),
        ]
    }

    // MARK: - Round trip

    func testSaveThenLoadPreservesSessionsAndActivePointer() throws {
        let original = sampleSessions()
        let activeId = original[1].id

        try SessionPersistence.save(original, activeSessionId: activeId, to: fileURL)
        let loaded = try SessionPersistence.load(from: fileURL)

        XCTAssertEqual(loaded?.sessions.count, 2)
        XCTAssertEqual(loaded?.sessions.map(\.id), original.map(\.id))
        XCTAssertEqual(loaded?.sessions.first?.customCommand, "claude --resume")
        XCTAssertEqual(loaded?.sessions.first?.isSleeping, true)
        XCTAssertEqual(loaded?.activeSessionId, activeId)
    }

    func testConversationRecoveryRequiresExplicitResumeAndCancelsQueuedPrompts() throws {
        var session = TerminalSession(projectName: "fixture", workingDirectory: "/original", started: true)
        let pane = session.focusedPaneId
        let ref = ExternalConversationReference(id: .init(provider: .codex, sessionID: "external_1"), directory: "/original", storageRoot: "/profile")
        _ = session.taskQueue.enqueue("must not replay", forPane: pane)
        session.authorizeConversation(ref, paneId: pane)
        XCTAssertFalse(session.requiresConversationResume(pane))
        XCTAssertEqual(session.taskQueue.pendingCount, 0)
        // Even a queued prompt left by a previous writer must not survive recovery.
        _ = session.taskQueue.enqueue("old prompt", forPane: pane)
        try SessionPersistence.save([PersistedSession(from: session)], activeSessionId: session.id, to: fileURL)
        let restored = TerminalSession(persisted: try XCTUnwrap(SessionPersistence.load(from: fileURL)?.sessions.first))
        XCTAssertEqual(restored.conversationRefs[pane], ref)
        XCTAssertTrue(restored.requiresConversationResume(pane))
        XCTAssertTrue(restored.authorizedConversationPanes.isEmpty)
        XCTAssertEqual(restored.taskQueue.pendingCount, 0)
        XCTAssertNil(restored.taskQueue.runningTask)
        XCTAssertTrue(ref.sameConversation(as: .init(id: ref.id, directory: "/later", storageRoot: ref.storageRoot)))
        XCTAssertFalse(ref.sameConversation(as: .init(id: ref.id, directory: ref.directory, storageRoot: "/other")))
        let legacy = TerminalSession(persisted: sampleSessions()[0])
        XCTAssertFalse(legacy.requiresConversationResume(legacy.focusedPaneId))
    }

    /// A stale pointer (session closed elsewhere) must not leave the store
    /// pointing at nothing — fall back to the first session instead.
    func testUnknownActivePointerFallsBackToFirstSession() throws {
        let original = sampleSessions()
        try SessionPersistence.save(original, activeSessionId: UUID(), to: fileURL)

        let loaded = try SessionPersistence.load(from: fileURL)
        XCTAssertEqual(loaded?.activeSessionId, original[0].id)
    }

    func testSavingTwiceReplacesThePreviousContents() throws {
        try SessionPersistence.save(sampleSessions(), activeSessionId: nil, to: fileURL)
        let single = [PersistedSession(
            id: UUID(), projectName: "only", projectPath: nil, workingDirectory: "/x",
            splitRoot: nil, focusedPaneId: nil, isSleeping: nil, notificationsMuted: nil,
            customCommand: nil, worktreeBranch: nil, worktreeRepoRoot: nil, createdAt: nil
        )]
        try SessionPersistence.save(single, activeSessionId: single[0].id, to: fileURL)

        let loaded = try SessionPersistence.load(from: fileURL)
        XCTAssertEqual(loaded?.sessions.count, 1)
        XCTAssertEqual(loaded?.sessions.first?.projectName, "only")
    }

    // MARK: - Corruption recovery

    /// A blob that cannot decode must be preserved for inspection, never
    /// silently dropped nor overwritten by the next save.
    func testCorruptFileIsBackedUpAndLoadReturnsNil() throws {
        let corrupt = Data("this is not json".utf8)
        try corrupt.write(to: fileURL)

        XCTAssertNil(try SessionPersistence.load(from: fileURL))

        let siblings = try FileManager.default.contentsOfDirectory(atPath: workDir.path)
            .filter { $0.hasPrefix("sessions.corrupt-") }
        XCTAssertEqual(siblings.count, 1, "exactly one timestamped backup must exist")

        let backupData = try Data(contentsOf: workDir.appendingPathComponent(siblings[0]))
        XCTAssertEqual(backupData, corrupt, "the backup must hold the original bytes")
    }

    // MARK: - Legacy UserDefaults migration

    func testStoreAndRewritesRemainPrivate() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: workDir.path)
        try SessionPersistence.save(sampleSessions(), activeSessionId: nil, to: fileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path)
        try SessionPersistence.save(sampleSessions(), activeSessionId: nil, to: fileURL)
        let directory = try FileManager.default.attributesOfItem(atPath: workDir.path)
        let file = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        XCTAssertEqual((directory[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((file[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testLoadingTightensExistingStoreAndBackups() throws {
        try SessionPersistence.save(sampleSessions(), activeSessionId: nil, to: fileURL)
        let backup = workDir.appendingPathComponent("sessions.corrupt-old.json")
        try Data("fixture".utf8).write(to: backup)
        for file in [fileURL!, backup] {
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: workDir.path)
        _ = try SessionPersistence.load(from: fileURL)
        for file in [fileURL!, backup] {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: workDir.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testCorruptBackupsArePrivateAndDoNotCollide() throws {
        try Data("not JSON".utf8).write(to: fileURL)
        _ = try SessionPersistence.load(from: fileURL)
        _ = try SessionPersistence.load(from: fileURL)
        let backups = try FileManager.default.contentsOfDirectory(at: workDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("sessions.corrupt-") }
        XCTAssertEqual(backups.count, 2)
        for backup in backups {
            let attributes = try FileManager.default.attributesOfItem(atPath: backup.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            XCTAssertEqual(try Data(contentsOf: backup), Data("not JSON".utf8))
        }
    }

    func testFutureVersionCannotBeLoadedOrOverwrittenEvenWithChangedSchema() throws {
        let future = Data(#"{"version":999,"sessions":{"future":"schema"}}"#.utf8)
        try future.write(to: fileURL)
        XCTAssertThrowsError(try SessionPersistence.load(from: fileURL))
        XCTAssertThrowsError(try SessionPersistence.save(sampleSessions(), activeSessionId: nil, to: fileURL))
        XCTAssertEqual(try Data(contentsOf: fileURL), future)
    }

    func testSymlinkStoreDoesNotReadOrModifyItsTarget() throws {
        let target = workDir.appendingPathComponent("unrelated.json")
        let bytes = Data("private fixture".utf8)
        try bytes.write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: target)
        XCTAssertThrowsError(try SessionPersistence.load(from: fileURL))
        XCTAssertThrowsError(try SessionPersistence.save(sampleSessions(), activeSessionId: nil, to: fileURL))
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o644)
    }

    func testLegacyStoreReadsOldDefaultsKeys() throws {
        let suiteName = "legacy-test-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        defer { suite.removePersistentDomain(forName: suiteName) }

        let sessions = sampleSessions()
        let data = try JSONEncoder().encode(sessions)
        suite.set(data, forKey: "persistedSessions")
        suite.set(sessions[0].id.uuidString, forKey: "activeSessionId")

        let legacy = try SessionPersistence.legacyStore(in: suite)
        XCTAssertEqual(legacy?.sessions.count, 2)
        XCTAssertEqual(legacy?.activeSessionId, sessions[0].id)
    }

    func testLegacyStoreReturnsNilWithoutStoredDataOrWithGarbage() throws {
        let suite = UserDefaults(suiteName: "legacy-test-\(UUID().uuidString)")!
        XCTAssertNil(try SessionPersistence.legacyStore(in: suite))

        suite.set(Data("garbage".utf8), forKey: "persistedSessions")
        XCTAssertNil(try SessionPersistence.legacyStore(in: suite),
                     "undecodable legacy blobs are not worth migrating — start fresh")
    }
    private func oversizedQueueStore() throws -> Data {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(
            PersistedSessionsFile(sessions: sampleSessions(), activeSessionId: nil))) as? [String: Any])
        var sessions = try XCTUnwrap(object["sessions"] as? [[String: Any]])
        sessions[0]["taskQueue"] = ["tasks": (0..<150).map {
            ["id": UUID().uuidString, "prompt": "original \($0)", "state": "queued", "paneId": UUID().uuidString]
        }]
        object["sessions"] = sessions
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testOversizedDiskQueueIsBackedUpPrivatelyBeforeSavingNormalizedStore() throws {
        let original = try oversizedQueueStore()
        try original.write(to: fileURL)
        let store = try XCTUnwrap(SessionPersistence.load(from: fileURL))
        let backup = try XCTUnwrap(store.queueRecoveryBackupURL)
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        XCTAssertEqual(try Data(contentsOf: backup), original)
        XCTAssertEqual(store.sessions.first?.taskQueue?.pendingCount, 100)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: backup.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: workDir.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        try SessionPersistence.save(store.sessions, activeSessionId: store.activeSessionId, to: fileURL)
        XCTAssertNil(try SessionPersistence.load(from: fileURL)?.queueRecoveryBackupURL)
        XCTAssertEqual(try Data(contentsOf: backup), original)
    }

    func testQueueBackupFailurePropagatesAndPreservesOriginal() throws {
        let original = try oversizedQueueStore()
        try original.write(to: fileURL)
        XCTAssertThrowsError(try SessionPersistence.load(from: fileURL, queueBackup: { data, url in
            XCTAssertEqual(data, original)
            XCTAssertEqual(url, self.fileURL)
            throw CocoaError(.fileWriteNoPermission)
        }))
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: workDir.path), ["sessions.json"])
    }

    func testOversizedLegacyDefaultsAreBackedUpBeforeMigration() throws {
        let suiteName = "queue-legacy-\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: oversizedQueueStore()) as? [String: Any])
        let original = try JSONSerialization.data(withJSONObject: XCTUnwrap(envelope["sessions"]))
        suite.set(original, forKey: "persistedSessions")
        let store = try XCTUnwrap(SessionPersistence.legacyStore(in: suite, backupAt: fileURL))
        let backup = try XCTUnwrap(store.queueRecoveryBackupURL)
        XCTAssertEqual(try Data(contentsOf: backup), original)
        XCTAssertEqual(suite.data(forKey: "persistedSessions"), original)
        XCTAssertEqual(store.sessions.first?.taskQueue?.pendingCount, 100)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

}
