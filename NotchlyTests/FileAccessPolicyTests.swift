import XCTest
import Foundation
import Darwin

private nonisolated final class ImportReadSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var failed = false
    func read(_ url: URL) throws -> Data {
        try lock.withLock {
            if !failed {
                failed = true
                throw BoundedFileIO.posixError(at: url, code: EPERM)
            }
            return Data("recovered fixture\n".utf8)
        }
    }
}

@MainActor
final class FileAccessPolicyTests: XCTestCase {
    private let path = URL(fileURLWithPath: "/fixture/project/data.txt")

    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func issue(_ error: Error) -> FileAccessIssue? {
        FileAccessIssue.from(error, operation: .preview, url: path)
    }

    func testOnlyStructuredPrivacyDenialOffersFullDiskAccessHelp() throws {
        let denied = try XCTUnwrap(issue(BoundedFileIO.posixError(at: path, code: EPERM)))
        XCTAssertTrue(denied.offersFullDiskAccess)
        XCTAssertEqual(denied.operation, .preview)
        XCTAssertEqual(denied.path, path.path)
        XCTAssertEqual(FileAccessSettings.options(for: denied), [.filesAndFolders, .fullDiskAccess])
        let ordinary = try XCTUnwrap(issue(BoundedFileIO.posixError(at: path, code: EACCES)))
        XCTAssertFalse(ordinary.offersFullDiskAccess)
        XCTAssertEqual(FileAccessSettings.options(for: ordinary), [])
    }

    func testFoundationWrappersUseUnderlyingErrnoInsteadOfGuessing() throws {
        for code in [EPERM, EACCES, ENOENT, ENOSPC] {
            let error = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError,
                userInfo: [NSUnderlyingErrorKey: BoundedFileIO.posixError(at: path, code: code)])
            let result = issue(error)
            if code == EPERM { XCTAssertEqual(result?.kind, .privacyRestriction) }
            else if code == EACCES { XCTAssertEqual(result?.kind, .filePermissions) }
            else { XCTAssertNil(result) }
        }
    }

    func testAmbiguousCocoaPermissionErrorsDoNotSuggestFDA() throws {
        for code in [NSFileReadNoPermissionError, NSFileWriteNoPermissionError] {
            let value = try XCTUnwrap(issue(NSError(domain: NSCocoaErrorDomain, code: code)))
            XCTAssertEqual(value.kind, .filePermissions)
            XCTAssertFalse(value.offersFullDiskAccess)
        }
    }

    func testUnrelatedFailuresAndProcessTextCannotPromoteToPrivacyHelp() {
        for code in [ENOENT, EIO, ENOSPC, EROFS, ELOOP, ETIMEDOUT, EINVAL] {
            XCTAssertNil(issue(BoundedFileIO.posixError(at: path, code: code)))
        }
        for domain in ["Notchly.Git", "terminal-output", "unknown"] {
            XCTAssertNil(issue(NSError(domain: domain, code: Int(EPERM), userInfo: [
                NSLocalizedDescriptionKey: "Operation not permitted. Permission denied. Grant Full Disk Access.",
            ])))
        }
        XCTAssertNil(issue(BoundedFileIO.Failure.invalidFile))
        XCTAssertNil(issue(BoundedFileIO.Failure.tooLarge))
        XCTAssertNil(issue(SessionPersistenceError.unsupportedVersion(999)))
    }

    func testCancellationAndRemoteURLsCannotRequestDiskAccess() {
        XCTAssertNil(issue(CancellationError()))
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError,
            userInfo: [NSUnderlyingErrorKey: BoundedFileIO.posixError(at: path, code: EPERM)])
        XCTAssertNil(issue(wrapped))
        XCTAssertNil(issue(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled,
            userInfo: [NSUnderlyingErrorKey: BoundedFileIO.posixError(at: path, code: EPERM)])))
        XCTAssertNil(FileAccessIssue.from(BoundedFileIO.posixError(at: path, code: EPERM), operation: .preview,
                                         url: URL(string: "https://example.com/file")!))
    }

    func testUnderlyingErrorTraversalIsBounded() {
        var error = BoundedFileIO.posixError(at: path, code: EPERM)
        for _ in 0..<7 { error = NSError(domain: "wrapper", code: 0, userInfo: [NSUnderlyingErrorKey: error]) }
        XCTAssertTrue(issue(error)?.offersFullDiskAccess == true)
        error = NSError(domain: "wrapper", code: 0, userInfo: [NSUnderlyingErrorKey: error])
        XCTAssertNil(issue(error))
    }

    func testManualHelpHasOnlyTheNarrowerSettingsDestination() {
        XCTAssertEqual(FileAccessSettings.options(for: nil), [.filesAndFolders])
        XCTAssertEqual(FileAccessSettings.filesAndFolders.url.absoluteString,
                       "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")
        XCTAssertEqual(FileAccessSettings.fullDiskAccess.url.absoluteString,
                       "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
    }

    func testPreviewReportsARealDenialWithoutChoosingExternalFallback() throws {
        for code in [EPERM, EACCES] {
            let result = try PreviewFileLoader.load(path, reader: { throw BoundedFileIO.posixError(at: $0, code: code) })
            guard case .accessDenied(let issue) = result else { return XCTFail("denial was masked") }
            XCTAssertEqual(issue.offersFullDiskAccess, code == EPERM)
            XCTAssertEqual(issue.path, path.path)
        }
        guard case .unavailable = try PreviewFileLoader.load(path, reader: { throw BoundedFileIO.posixError(at: $0, code: ENOENT) }) else {
            return XCTFail("missing file requested access")
        }
    }

    func testPreviewCancellationWinsOverAnErrorThatArrivesLate() async throws {
        let task = Task {
            try PreviewFileLoader.load(path, reader: {
                withUnsafeCurrentTask { $0?.cancel() }
                throw BoundedFileIO.posixError(at: $0, code: EPERM)
            })
        }
        do { _ = try await task.value; XCTFail("cancelled load offered access") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testFailedImportDoesNotSeedOrPersistAndCanBeRetriedExplicitly() async throws {
        let root = try temporary(), preferences = PrivacyPreferences(initial: .init(zshImport: true))
        let sequence = ImportReadSequence()
        let store = CommandStore(baseDir: root.appendingPathComponent("commands"), historyURL: root.appendingPathComponent("zsh"),
                                 privacy: preferences, historyReader: { try sequence.read($0) })
        store.importHistoryIfNeeded(for: "/fixture")
        let commands = await store.commands(for: "/fixture")
        let failed = await store.importIssue()
        XCTAssertTrue(commands.isEmpty)
        XCTAssertEqual(failed?.operation, .zshImport)
        XCTAssertTrue(failed?.offersFullDiskAccess == true)
        store.flushSync()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("commands").path).isEmpty)
        store.importHistoryIfNeeded(for: "/another-pane")
        let automatic = await store.commands(for: "/another-pane")
        XCTAssertTrue(automatic.isEmpty, "new panes must not retry a denied import")
        store.importHistoryIfNeeded(for: "/fixture", retry: true)
        let retried = await store.commands(for: "/fixture")
        let cleared = await store.importIssue()
        XCTAssertTrue(retried.contains { $0.text == "recovered fixture" })
        XCTAssertNil(cleared)
        store.flushSync()
    }

    func testRevokedImportConsentDiscardsALatePermissionFailure() async throws {
        let root = try temporary(), preferences = PrivacyPreferences(initial: .init(zshImport: true))
        let entered = expectation(description: "reading"), gate = DispatchSemaphore(value: 0)
        let store = CommandStore(baseDir: root.appendingPathComponent("commands"), privacy: preferences, historyReader: { url in
            entered.fulfill()
            guard gate.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
            throw BoundedFileIO.posixError(at: url, code: EPERM)
        })
        store.importHistoryIfNeeded(for: "/fixture")
        await fulfillment(of: [entered], timeout: 2)
        preferences.set(false, for: .zshImport)
        gate.signal()
        let pendingIssue = await store.importIssue()
        XCTAssertNil(pendingIssue)
        let commands = await store.commands(for: "/fixture")
        XCTAssertTrue(commands.isEmpty)
        store.flushSync()
    }

    func testDisabledImportNeverReadsOrGeneratesAHelpRequest() async throws {
        let store = CommandStore(baseDir: try temporary(), privacy: PrivacyPreferences(), historyReader: { _ in
            XCTFail("no consent, no read")
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        })
        store.importHistoryIfNeeded(for: "/fixture")
        let result = await store.importIssue()
        XCTAssertNil(result)
    }

    func testHistoryPreservesActualPermissionFailureAndPath() async throws {
        let root = try temporary(), pane = UUID()
        let history = SessionHistoryManager(baseDir: root, privacy: PrivacyPreferences(), historyReader: { url in
            throw BoundedFileIO.posixError(at: url, code: EPERM)
        })
        let result: Result<String, Error> = await withCheckedContinuation { continuation in
            history.readHistoryAsync(for: pane) { continuation.resume(returning: $0) }
        }
        guard case .failure(let error) = result else { return XCTFail("denial returned empty history") }
        let value = FileAccessIssue.from(error, operation: .history, url: history.logPath(for: pane))
        XCTAssertEqual(value?.path, history.logPath(for: pane).path)
        XCTAssertTrue(value?.offersFullDiskAccess == true)
    }

    func testMissingHistoryIsEmptyWithoutRequestingPermission() async throws {
        let history = SessionHistoryManager(baseDir: try temporary(), privacy: PrivacyPreferences())
        let result: Result<String, Error> = await withCheckedContinuation { continuation in
            history.readHistoryAsync(for: UUID()) { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(try result.get(), "")
    }

    func testActualReadAndSessionLoadKeepPermissionDenialInsteadOfPretendingTheFileIsMissing() throws {
        let root = try temporary(), file = root.appendingPathComponent("sessions.json")
        let bytes = Data("must be preserved".utf8)
        try bytes.write(to: file)
        XCTAssertEqual(chmod(file.path, 0), 0)
        defer { _ = chmod(file.path, 0o600) }
        for read in [{ _ = try BoundedFileIO.read(at: file, maxBytes: 1024) }, { _ = try SessionPersistence.load(from: file) }] {
            XCTAssertThrowsError(try read()) { error in
                XCTAssertEqual((error as NSError).domain, NSPOSIXErrorDomain)
                XCTAssertEqual((error as NSError).code, Int(EACCES))
                XCTAssertEqual((error as NSError).userInfo[NSFilePathErrorKey] as? String, file.path)
            }
        }
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testPreviewPathResolutionReachesTheActualReadWhenMetadataIsDenied() throws {
        for code in [EPERM, EACCES] {
            let hit = try XCTUnwrap(PreviewPathResolver.resolve("src/private.swift:42:7", directory: "/fixture", inspect: {
                throw BoundedFileIO.posixError(at: $0, code: code)
            }))
            XCTAssertEqual(hit.url.path, "/fixture/src/private.swift")
            XCTAssertEqual(hit.line, 42)
            XCTAssertFalse(hit.isDirectory)
            guard case .accessDenied(let issue) = try PreviewFileLoader.load(hit.url, reader: {
                throw BoundedFileIO.posixError(at: $0, code: code)
            }) else { return XCTFail("denied path did not reach contextual help") }
            XCTAssertEqual(issue.offersFullDiskAccess, code == EPERM)
        }
    }

    func testPathResolutionPreservesLiteralColonNamesAndDirectoryRouting() throws {
        let root = try temporary()
        let colon = root.appendingPathComponent("file:42")
        try Data().write(to: colon)
        let direct = try XCTUnwrap(PreviewPathResolver.resolve(colon.path, directory: nil))
        XCTAssertEqual(direct.url, colon)
        XCTAssertNil(direct.line)
        let directory = try XCTUnwrap(PreviewPathResolver.resolve(root.path, directory: nil))
        XCTAssertTrue(directory.isDirectory)
        XCTAssertNil(PreviewPathResolver.resolve("missing", directory: root.path))
        XCTAssertNil(PreviewPathResolver.resolve("file://remote.example/private", directory: root.path))
        XCTAssertNil(PreviewPathResolver.resolve("relative.txt", directory: nil))
    }

    func testActualDeniedParentIsNotSilentlyTreatedAsAMissingPreviewPath() throws {
        let root = try temporary(), parent = root.appendingPathComponent("private")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let file = parent.appendingPathComponent("data.txt")
        try Data("fixture".utf8).write(to: file)
        XCTAssertEqual(chmod(parent.path, 0), 0)
        defer { _ = chmod(parent.path, 0o700) }
        let hit = try XCTUnwrap(PreviewPathResolver.resolve(file.path + ":2", directory: nil))
        XCTAssertEqual(hit.url, file)
        XCTAssertEqual(hit.line, 2)
        guard case .accessDenied(let issue) = try PreviewFileLoader.load(hit.url) else { return XCTFail("denial was lost") }
        XCTAssertFalse(issue.offersFullDiskAccess)
    }

    func testManualRetryAlsoWorksFromAPreviouslySeededDirectory() async throws {
        let root = try temporary(), preferences = PrivacyPreferences(initial: .init(zshImport: true))
        let external = root.appendingPathComponent("zsh")
        try Data("first fixture\n".utf8).write(to: external)
        let store = CommandStore(baseDir: root.appendingPathComponent("commands"), historyURL: external, privacy: preferences)
        store.importHistoryIfNeeded(for: "/first")
        _ = await store.commands(for: "/first")
        store.flushSync()
        preferences.set(true, for: .commands)
        XCTAssertEqual(chmod(external.path, 0), 0)
        defer { _ = chmod(external.path, 0o600) }
        store.importHistoryIfNeeded(for: "/second")
        let failure = await store.importIssue()
        XCTAssertNotNil(failure)
        XCTAssertEqual(chmod(external.path, 0o600), 0)
        try Data("new fixture\n".utf8).write(to: external)
        store.importHistoryIfNeeded(for: "/first", retry: true)
        let updated = await store.commands(for: "/first")
        let cleared = await store.importIssue()
        XCTAssertTrue(updated.contains { $0.text == "new fixture" })
        XCTAssertNil(cleared)
        store.flushSync()
    }

    func testDeletionPreservesTheFailedEntryAndItsActualUnixError() throws {
        let root = try temporary(), file = root.appendingPathComponent(UUID().uuidString + ".log")
        let bytes = Data("preserve after failure".utf8)
        try bytes.write(to: file)
        XCTAssertEqual(chmod(root.path, 0o500), 0)
        defer { _ = chmod(root.path, 0o700) }
        XCTAssertThrowsError(try PrivacyDataDeletion.erase(in: root, scope: .history)) { error in
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, NSPOSIXErrorDomain)
            XCTAssertEqual(nsError.code, Int(EACCES))
            XCTAssertEqual(nsError.userInfo[NSFilePathErrorKey] as? String, file.path)
            let issue = FileAccessIssue.from(error, operation: .dataDeletion, url: file)
            XCTAssertFalse(issue?.offersFullDiskAccess ?? true)
        }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testNonRegularSessionStoreCannotBlockOrSuggestFDA() throws {
        let root = try temporary(), fifo = root.appendingPathComponent("sessions.json")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertThrowsError(try SessionPersistence.load(from: fifo)) { error in XCTAssertNil(issue(error)) }
    }
}
