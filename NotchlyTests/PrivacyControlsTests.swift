import XCTest
import Foundation
import Darwin

@MainActor
final class PrivacyControlsTests: XCTestCase {
    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func defaults() -> UserDefaults {
        let suite = "NotchlyPrivacyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func enabled() -> PrivacyPreferences {
        PrivacyPreferences(initial: .init(terminalOutput: true, commands: true, zshImport: true))
    }

    func testFreshInstallStartsPrivateAndPersistsIndependentChoices() async throws {
        let defaults = defaults()
        let preferences = PrivacyPreferences(defaults: defaults)
        await preferences.initializeIfNeeded(at: try temporary())
        XCTAssertEqual(preferences.snapshot.values, .init())
        let historyEpoch = preferences.snapshot.historyEpoch
        preferences.set(true, for: .commands)
        XCTAssertEqual(preferences.snapshot.historyEpoch, historyEpoch)
        XCTAssertEqual(PrivacyPreferences(defaults: defaults).snapshot.values,
                       .init(terminalOutput: false, commands: true, zshImport: false))
        let commandEpoch = preferences.snapshot.commandEpoch
        preferences.set(true, for: .terminalOutput)
        XCTAssertEqual(preferences.snapshot.commandEpoch, commandEpoch)
        preferences.set(true, for: .zshImport)
        preferences.set(false, for: .commands)
        XCTAssertEqual(PrivacyPreferences(defaults: defaults).snapshot.values,
                       .init(terminalOutput: true, commands: false, zshImport: true))
    }

    func testLegacyMigrationPreservesCaptureButRequiresFreshZshConsent() async throws {
        for marker in ["sessions.json", "history", "commands", "legacyDefaults"] {
            let root = try temporary(), defaults = defaults()
            if marker == "legacyDefaults" { defaults.set(Data("fixture".utf8), forKey: "persistedSessions") }
            else { try Data().write(to: root.appendingPathComponent(marker)) }
            let preferences = PrivacyPreferences(defaults: defaults)
            await preferences.initializeIfNeeded(at: root)
            XCTAssertEqual(preferences.snapshot.values, .init(terminalOutput: true, commands: true, zshImport: false))
            preferences.set(false, for: .terminalOutput)
            await preferences.initializeIfNeeded(at: root)
            XCTAssertFalse(preferences.snapshot.values.terminalOutput)
        }
    }

    func testInvalidStoredPreferencesFailClosedAndAreNotMigratedToCapture() async throws {
        let defaults = defaults(), root = try temporary()
        defaults.set(Data("invalid".utf8), forKey: PrivacyPreferences.defaultsKey)
        try Data().write(to: root.appendingPathComponent("sessions.json"))
        let preferences = PrivacyPreferences(defaults: defaults)
        await preferences.initializeIfNeeded(at: root)
        XCTAssertEqual(preferences.snapshot.values, .init())
    }

    func testInvalidPreferenceTypeAlsoFailsClosed() async throws {
        let defaults = defaults(), root = try temporary()
        defaults.set("invalid type", forKey: PrivacyPreferences.defaultsKey)
        try Data().write(to: root.appendingPathComponent("sessions.json"))
        let preferences = PrivacyPreferences(defaults: defaults)
        await preferences.initializeIfNeeded(at: root)
        XCTAssertEqual(preferences.snapshot.values, .init())
    }

    func testPrivacyChangesNotifyObserversOfTheExactPreferencesInstance() async {
        let preferences = PrivacyPreferences()
        let changed = expectation(description: "privacy notification")
        let observer = NotificationCenter.default.addObserver(forName: .notchlyPrivacyChanged, object: preferences, queue: .main) { notification in
            XCTAssertTrue(notification.object as? PrivacyPreferences === preferences)
            changed.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        preferences.set(true, for: .commands)
        await fulfillment(of: [changed], timeout: 2)
    }

    func testDisabledCaptureAndImportNeverRecordOrReadExternalHistory() async throws {
        let root = try temporary(), preferences = PrivacyPreferences()
        let store = CommandStore(baseDir: root.appendingPathComponent("commands"), privacy: preferences, historyReader: { _ in
            XCTFail("zsh must not be read without consent")
            return Data("sensitive import".utf8)
        })
        let history = SessionHistoryManager(baseDir: root.appendingPathComponent("history"), privacy: preferences)
        let pane = UUID()
        store.recordCommand("private command", in: "/fixture")
        store.importHistoryIfNeeded(for: "/fixture")
        history.appendData(Data("private output".utf8), for: pane)
        let commands = await store.commands(for: "/fixture")
        XCTAssertTrue(commands.isEmpty)
        store.flushSync(); history.flushSync()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("commands").path).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: history.logPath(for: pane).path))
    }

    func testRecordingAndImportAreIndependent() async throws {
        let root = try temporary(), preferences = PrivacyPreferences()
        let external = root.appendingPathComponent("zsh")
        try Data("imported fixture\n".utf8).write(to: external)
        let store = CommandStore(baseDir: root.appendingPathComponent("commands"), historyURL: external, privacy: preferences)
        preferences.set(true, for: .commands)
        store.importHistoryIfNeeded(for: "/record")
        store.recordCommand("recorded fixture", in: "/record")
        let recorded = await store.commands(for: "/record")
        XCTAssertEqual(recorded.map(\.text), ["recorded fixture"])
        store.flushSync()
        preferences.set(false, for: .commands)
        preferences.set(true, for: .zshImport)
        store.recordCommand("do not record", in: "/import")
        store.importHistoryIfNeeded(for: "/import")
        let imported = await store.commands(for: "/import")
        XCTAssertTrue(imported.contains { $0.text == "imported fixture" })
        XCTAssertFalse(imported.contains { $0.text == "do not record" })
        store.flushSync()
    }

    func testDisableDiscardsBuffersButKeepsAlreadyPersistedData() async throws {
        let root = try temporary(), preferences = enabled()
        let store = CommandStore(baseDir: root.appendingPathComponent("commands"), privacy: preferences)
        let history = SessionHistoryManager(baseDir: root.appendingPathComponent("history"), privacy: preferences)
        let pane = UUID()
        store.recordCommand("saved", in: "/fixture")
        history.appendData(Data("saved".utf8), for: pane)
        store.flushSync(); history.flushSync()
        store.recordCommand("pending", in: "/fixture")
        history.appendData(Data("pending".utf8), for: pane)
        _ = await store.cacheCounts()
        _ = await history.cacheCounts()
        preferences.set(false, for: .commands)
        preferences.set(false, for: .terminalOutput)
        store.flushSync(); history.flushSync()
        let commands = await store.commands(for: "/fixture")
        XCTAssertEqual(commands.map(\.text), ["saved"])
        XCTAssertEqual(try String(contentsOf: history.logPath(for: pane), encoding: .utf8), "saved")
        let counts = await history.cacheCounts()
        XCTAssertEqual(counts.pending, 0)
        XCTAssertEqual(counts.handles, 0)
    }

    func testBlockedImportIsDiscardedAfterConsentIsRevoked() async throws {
        let root = try temporary(), preferences = enabled()
        let entered = expectation(description: "import reading"), gate = DispatchSemaphore(value: 0)
        let store = CommandStore(baseDir: root.appendingPathComponent("commands"), privacy: preferences, historyReader: { _ in
            XCTAssertFalse(Thread.isMainThread)
            entered.fulfill()
            guard gate.wait(timeout: .now() + 5) == .success else { throw BoundedFileIO.Failure.invalidFile }
            return Data("stale sensitive command\n".utf8)
        })
        store.importHistoryIfNeeded(for: "/fixture")
        await fulfillment(of: [entered], timeout: 2)
        preferences.set(false, for: .zshImport)
        gate.signal()
        let commands = await store.commands(for: "/fixture")
        XCTAssertTrue(commands.isEmpty)
        store.flushSync()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("commands").path).isEmpty)
    }

    func testEraseClearsDiskCachesAndBuffersAndStaysDisabledAfterRestart() async throws {
        let root = try temporary(), defaults = defaults()
        let preferences = PrivacyPreferences(defaults: defaults)
        preferences.set(true, for: .terminalOutput)
        preferences.set(true, for: .commands)
        preferences.set(true, for: .zshImport)
        let external = root.appendingPathComponent(".zsh_history"), bytes = Data("external command\n".utf8)
        try bytes.write(to: external)
        let store = CommandStore(baseDir: root.appendingPathComponent("commands"), historyURL: external, privacy: preferences)
        let history = SessionHistoryManager(baseDir: root.appendingPathComponent("history"), privacy: preferences)
        let autocomplete = AutocompleteEngine(store: store, privacy: preferences)
        let pane = UUID()
        store.importHistoryIfNeeded(for: "/fixture")
        history.appendData(Data("saved output".utf8), for: pane)
        store.flushSync(); history.flushSync()
        _ = await autocomplete.suggestions(for: "external", in: "/fixture")
        let cached = await autocomplete.cachedCommandCount
        XCTAssertGreaterThan(cached, 0)
        store.recordCommand("pending command", in: "/fixture")
        history.appendData(Data("pending output".utf8), for: pane)
        try await PrivacyDataDeletion.eraseHistoryAndCommands(privacy: preferences, history: history, commands: store, autocomplete: autocomplete)
        store.recordCommand("after erase", in: "/fixture")
        store.importHistoryIfNeeded(for: "/fixture")
        history.appendData(Data("after erase".utf8), for: pane)
        store.flushSync(); history.flushSync()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("commands").path).isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("history").path).isEmpty)
        let suggestions = await autocomplete.suggestions(for: "external", in: "/fixture")
        let remaining = await autocomplete.cachedCommandCount
        XCTAssertTrue(suggestions.isEmpty)
        XCTAssertEqual(remaining, 0)
        XCTAssertEqual(PrivacyPreferences(defaults: defaults).snapshot.values, .init())
        XCTAssertEqual(try Data(contentsOf: external), bytes)
        XCTAssertFalse(preferences.snapshot.isErasing)
    }

    func testRevokingConsentDropsCachedZshDataBeforeASecondImport() async throws {
        let root = try temporary(), preferences = enabled()
        let external = root.appendingPathComponent("zsh")
        try Data("old import\n".utf8).write(to: external)
        let store = CommandStore(baseDir: root.appendingPathComponent("commands"), historyURL: external, privacy: preferences)
        store.importHistoryIfNeeded(for: "/first")
        _ = await store.commands(for: "/first")
        store.flushSync()
        preferences.set(false, for: .zshImport)
        try Data("new import\n".utf8).write(to: external)
        preferences.set(true, for: .zshImport)
        store.importHistoryIfNeeded(for: "/second")
        let commands = await store.commands(for: "/second")
        XCTAssertTrue(commands.contains { $0.text == "new import" })
        XCTAssertFalse(commands.contains { $0.text == "old import" })
        store.flushSync()
    }

    func testDisablingAndImmediatelyReenablingOutputDoesNotResurrectPendingBytes() async throws {
        let preferences = enabled(), pane = UUID()
        let history = SessionHistoryManager(baseDir: try temporary(), privacy: preferences)
        history.appendData(Data("discard".utf8), for: pane)
        _ = await history.cacheCounts()
        preferences.set(false, for: .terminalOutput)
        preferences.set(true, for: .terminalOutput)
        history.appendData(Data("keep".utf8), for: pane)
        history.flushSync()
        XCTAssertEqual(try String(contentsOf: history.logPath(for: pane), encoding: .utf8), "keep")
    }

    func testBackupDeletionRecognizesActualRecoveryFilesWithoutReplacingSessions() async throws {
        let root = try temporary(), bytes = Data("broken sessions".utf8)
        let sessions = root.appendingPathComponent("sessions.json")
        try bytes.write(to: sessions)
        let store = SessionFileStore(url: sessions, legacyDefaults: nil)
        let loaded = await store.load()
        if case .failure(let error) = loaded { XCTFail("\(error)") }
        let backups = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("sessions.corrupt-") }
        XCTAssertEqual(backups.count, 1)
        try await store.eraseRecoveryBackups()
        XCTAssertEqual(try Data(contentsOf: sessions), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["sessions.json"])
    }

    func testMainActorRemainsResponsiveAndOldLoadIsDiscardedDuringErase() async throws {
        let root = try temporary(), preferences = enabled()
        let entered = expectation(description: "disk read"), gate = DispatchSemaphore(value: 0)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let bytes = try encoder.encode(CommandFile(commands: [.init(text: "sensitive", count: 1, lastUsed: .distantPast)]))
        let store = CommandStore(baseDir: root.appendingPathComponent("commands"), privacy: preferences, fileReader: { _ in
            entered.fulfill()
            guard gate.wait(timeout: .now() + 5) == .success else { throw BoundedFileIO.Failure.invalidFile }
            return bytes
        })
        let history = SessionHistoryManager(baseDir: root.appendingPathComponent("history"), privacy: preferences)
        let loading = Task { await store.commands(for: "/fixture") }
        await fulfillment(of: [entered], timeout: 2)
        let erasing = Task {
            try await PrivacyDataDeletion.eraseHistoryAndCommands(privacy: preferences, history: history, commands: store,
                autocomplete: AutocompleteEngine(store: store, privacy: preferences))
        }
        // Let erasure suspend behind the blocked disk worker while MainActor continues.
        while !preferences.snapshot.isErasing { await Task.yield() }
        XCTAssertTrue(Thread.isMainThread)
        preferences.set(true, for: .zshImport)
        XCTAssertFalse(preferences.snapshot.values.zshImport)
        gate.signal()
        let loaded = await loading.value
        XCTAssertTrue(loaded.isEmpty)
        try await erasing.value
    }

    func testHistoryCallbackAlreadyQueuedOnMainCannotPublishErasedOutput() async throws {
        let preferences = enabled()
        let reader = SessionHistoryManager(baseDir: try temporary(), privacy: preferences)
        let pane = UUID()
        reader.appendData(Data("sensitive output".utf8), for: pane)
        reader.flushSync()
        let delivered = expectation(description: "callback")
        reader.readHistoryAsync(for: pane) { result in
            guard case .failure(let error) = result else { return XCTFail("stale callback succeeded") }
            XCTAssertTrue(error is CancellationError)
            delivered.fulfill()
        }
        reader.flushSync()
        preferences.disableForErasure()
        preferences.finishErasure()
        await fulfillment(of: [delivered], timeout: 2)
    }

    func testDeletionUnlinksSpecialEntriesWithoutFollowingTargetsAndReportsDirectories() throws {
        let root = try temporary(), outside = try temporary()
        let secret = outside.appendingPathComponent("keep")
        try Data("keep".utf8).write(to: secret)
        let link = root.appendingPathComponent(UUID().uuidString + ".log")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let fifo = root.appendingPathComponent(UUID().uuidString + ".log")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let directory = root.appendingPathComponent(UUID().uuidString + ".log")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("keep nested".utf8).write(to: directory.appendingPathComponent("keep"))
        XCTAssertThrowsError(try PrivacyDataDeletion.erase(in: root, scope: .history))
        XCTAssertEqual(try String(contentsOf: secret, encoding: .utf8), "keep")
        XCTAssertFalse(FileManager.default.fileExists(atPath: link.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fifo.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("keep").path))
        let rootLink = try temporary().appendingPathComponent("root")
        try FileManager.default.createSymbolicLink(at: rootLink, withDestinationURL: outside)
        XCTAssertThrowsError(try PrivacyDataDeletion.erase(in: rootLink, scope: .history))
    }

    func testFailedHistoryDeletionStillErasesCommandsAndKeepsCaptureDisabled() async throws {
        let root = try temporary(), preferences = enabled()
        let historyRoot = root.appendingPathComponent("history")
        let blocked = historyRoot.appendingPathComponent(UUID().uuidString + ".log")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        let history = SessionHistoryManager(baseDir: historyRoot, privacy: preferences)
        let store = CommandStore(baseDir: root.appendingPathComponent("commands"), privacy: preferences)
        store.recordCommand("remove despite error", in: "/fixture"); store.flushSync()
        do {
            try await PrivacyDataDeletion.eraseHistoryAndCommands(privacy: preferences, history: history, commands: store,
                autocomplete: AutocompleteEngine(store: store, privacy: preferences))
            XCTFail("partial deletion must report an error")
        } catch {}
        XCTAssertEqual(preferences.snapshot.values, .init())
        XCTAssertFalse(preferences.snapshot.isErasing)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("commands").path).isEmpty)
    }

    func testBackupDeletionPreservesSessionsExternalFilesAndUnknownNames() async throws {
        let root = try temporary()
        let kept = ["sessions.json", "sessions.corrupt-unknown.json", "sessions.queue-recovery-unknown.json", "unrelated.json", ".zsh_history"]
        let erased = ["sessions.queue-recovery-\(UUID().uuidString).json", "sessions.corrupt-1720000000-\(UUID().uuidString).json"]
        for name in kept + erased { try Data(name.utf8).write(to: root.appendingPathComponent(name)) }
        let store = SessionFileStore(url: root.appendingPathComponent("sessions.json"), legacyDefaults: nil)
        try await store.eraseRecoveryBackups()
        for name in kept { XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8), name) }
        for name in erased { XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path)) }
    }

    func testScopesOnlyMatchExactAppOwnedFilenames() throws {
        let root = try temporary()
        let command = String(repeating: "a", count: 64) + ".json", history = UUID().uuidString + ".log"
        let kept = ["sessions.json", "unknown.log", "abc.json", String(repeating: "g", count: 64) + ".json"]
        for name in kept + [command, history] { try Data().write(to: root.appendingPathComponent(name)) }
        try PrivacyDataDeletion.erase(in: root, scope: .commands)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(history).path))
        try PrivacyDataDeletion.erase(in: root, scope: .history)
        for name in kept { XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(command).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(history).path))
        XCTAssertNoThrow(try PrivacyDataDeletion.erase(in: root.appendingPathComponent("missing"), scope: .history))
    }
}
