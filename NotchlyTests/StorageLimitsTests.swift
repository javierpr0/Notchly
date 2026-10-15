import XCTest
import Foundation
import Darwin

@MainActor
final class StorageLimitsTests: XCTestCase {
    private var privacy: PrivacyPreferences {
        PrivacyPreferences(initial: .init(terminalOutput: true, commands: true, zshImport: true))
    }

    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testHistoryRotatesWithoutNewlinesAndNeverExceedsFiveMiB() async throws {
        let root = try temporary()
        let manager = SessionHistoryManager(baseDir: root, privacy: privacy)
        let pane = UUID()
        for _ in 0..<8 { manager.appendData(Data(repeating: 65, count: 1024 * 1024), for: pane) }
        let counts = await manager.cacheCounts()
        XCTAssertLessThanOrEqual(counts.handles, 8)
        manager.flushSync()
        let data = try Data(contentsOf: manager.logPath(for: pane))
        XCTAssertGreaterThan(data.count, 0)
        XCTAssertLessThanOrEqual(data.count, SessionHistoryManager.maxFileSize)
        XCTAssertTrue(data.allSatisfy { $0 == 65 })
        let attributes = try FileManager.default.attributesOfItem(atPath: manager.logPath(for: pane).path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testHistoryKeepsRecentOutputAndFlushesPendingWritesBeforeRead() async throws {
        let manager = SessionHistoryManager(baseDir: try temporary(), privacy: privacy)
        let pane = UUID()
        var oversized = Data(repeating: 65, count: 8 * 1024 * 1024)
        oversized.append(Data("\nLAST_RESPONSE\n".utf8))
        manager.appendData(oversized, for: pane)
        let result = await withCheckedContinuation { continuation in
            manager.readHistoryAsync(for: pane) { continuation.resume(returning: (try? $0.get()) ?? "") }
        }
        XCTAssertTrue(result.hasSuffix("LAST_RESPONSE\n"))
        XCTAssertLessThanOrEqual(result.utf8.count, SessionHistoryManager.maxFileSize)
        manager.appendData(Data("pending".utf8), for: pane)
        let next = await withCheckedContinuation { continuation in
            manager.readHistoryAsync(for: pane) { continuation.resume(returning: (try? $0.get()) ?? "") }
        }
        XCTAssertTrue(next.hasSuffix("pending"))
    }

    func testTailReaderRejectsFIFOAndSymlinkAndReadsOnlyTheWindow() throws {
        let root = try temporary()
        let file = root.appendingPathComponent("file")
        try Data(repeating: 65, count: 10 * 1024 * 1024).write(to: file)
        XCTAssertEqual(try BoundedFileIO.read(at: file, maxBytes: 1024, tail: true).count, 1024)
        XCTAssertThrowsError(try BoundedFileIO.read(at: file, maxBytes: 1024))
        let fifo = root.appendingPathComponent("fifo")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertThrowsError(try BoundedFileIO.read(at: fifo, maxBytes: 1024))
        let symlink = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: file)
        XCTAssertThrowsError(try BoundedFileIO.read(at: symlink, maxBytes: 1024))
    }

    func testTailAlignmentAndUTF8SurviveRotation() throws {
        let root = try temporary()
        let file = root.appendingPathComponent("tail")
        let data = Data((String(repeating: "á", count: 20) + "\nrecent €\n").utf8)
        try data.write(to: file)
        let tail = try BoundedFileIO.read(at: file, maxBytes: 20, tail: true, discardLeadingLine: true)
        XCTAssertEqual(String(data: tail, encoding: .utf8), "recent €\n")
        XCTAssertEqual(String(decoding: BoundedFileIO.cleanTail(data, maxBytes: 20), as: UTF8.self), "recent €\n")
    }

    func testRetentionPrioritizesFrequencyAndRecencyAndRejectsOversizeWithoutTruncating() {
        var commands = (0..<1_000).map { StoredCommand(text: "cmd \($0)", count: 1, lastUsed: Date(timeIntervalSince1970: Double($0))) }
        commands.append(StoredCommand(text: "favorite", count: 20, lastUsed: .distantPast))
        commands.append(StoredCommand(text: String(repeating: "a", count: 16_385), count: 100, lastUsed: Date()))
        commands.append(StoredCommand(text: "bad\u{1b}[201~", count: 100, lastUsed: Date()))
        let retained = CommandRetention.limit(commands)
        XCTAssertEqual(retained.count, 500)
        XCTAssertEqual(retained.first?.text, "favorite")
        XCTAssertEqual(retained[1].text, "cmd 999")
        XCTAssertFalse(retained.contains { $0.text.hasPrefix("aaa") || $0.text.hasPrefix("bad") })
        XCTAssertTrue(CommandRetention.accepts(String(repeating: "a", count: 16_384)))
        XCTAssertFalse(CommandRetention.accepts(String(repeating: "€", count: 5_462)))
    }

    func testImportLoadingAndRecordingStayBoundedAndPrivate() async throws {
        let root = try temporary()
        let history = root.appendingPathComponent("zsh_history")
        try Data((0..<1_000).map { ": \(1_700_000_000 + $0):0;fixture \($0)" }.joined(separator: "\n").utf8).write(to: history)
        let commandsRoot = root.appendingPathComponent("commands")
        let store = CommandStore(baseDir: commandsRoot, historyURL: history, privacy: privacy)
        store.importHistoryIfNeeded(for: "/fixture")
        let imported = await store.commands(for: "/fixture")
        XCTAssertEqual(imported.count, 500)
        XCTAssertEqual(imported.first?.text, "fixture 999")
        for i in 0..<1_000 { store.recordCommand("recorded \(i)", in: "/fixture") }
        store.recordCommand(String(repeating: "x", count: 16_385), in: "/fixture")
        let recorded = await store.commands(for: "/fixture")
        XCTAssertEqual(recorded.count, 500)
        XCTAssertTrue(recorded.allSatisfy { $0.text.hasPrefix("recorded ") })
        store.flushSync()
        let reopened = CommandStore(baseDir: commandsRoot, historyURL: history, privacy: privacy)
        let loaded = await reopened.commands(for: "/fixture")
        XCTAssertEqual(loaded.count, 500)
        XCTAssertEqual(Set(loaded.map(\.text)), Set(recorded.map(\.text)))
        let files = try FileManager.default.contentsOfDirectory(at: commandsRoot, includingPropertiesForKeys: nil)
        for file in files {
            XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        }
    }

    func testLegacyOversizedStoreIsTrimmedOnLoadAndSaved() async throws {
        let root = try temporary()
        let history = root.appendingPathComponent("missing-history")
        let store = CommandStore(baseDir: root, historyURL: history, privacy: privacy)
        store.recordCommand("create bucket", in: "/fixture")
        _ = await store.commands(for: "/fixture")
        store.flushSync()
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
        let legacy = CommandFile(commands: (0..<1_000).map { StoredCommand(text: "legacy \($0)", count: 1, lastUsed: Date(timeIntervalSince1970: Double($0))) })
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(legacy).write(to: file)
        let reopened = CommandStore(baseDir: root, historyURL: history, privacy: privacy)
        let loaded = await reopened.commands(for: "/fixture")
        XCTAssertEqual(loaded.count, 500)
        XCTAssertEqual(loaded.first?.text, "legacy 999")
        reopened.flushSync()
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode(CommandFile.self, from: Data(contentsOf: file)).commands.count, 500)
    }

    func testEvictionPreservesPendingSavesAndDoesNotReseedDeletedCommands() async throws {
        let root = try temporary()
        let history = root.appendingPathComponent("history")
        try Data("keep\ndelete me\n".utf8).write(to: history)
        let store = CommandStore(baseDir: root.appendingPathComponent("commands"), historyURL: history, privacy: privacy)
        store.importHistoryIfNeeded(for: "/first")
        _ = await store.commands(for: "/first")
        store.deleteCommand("delete me", in: "/first")
        for i in 0..<100 { store.recordCommand("retained \(i)", in: "/dir/\(i)") }
        let counts = await store.cacheCounts()
        XCTAssertLessThanOrEqual(counts.directories, 32)
        XCTAssertLessThanOrEqual(counts.pending, 32)
        XCTAssertLessThanOrEqual(counts.bytes, 8 * 1024 * 1024)
        store.importHistoryIfNeeded(for: "/first")
        let first = await store.commands(for: "/first")
        XCTAssertFalse(first.contains { $0.text == "delete me" })
        let evicted = await store.commands(for: "/dir/0")
        XCTAssertEqual(evicted.first?.text, "retained 0")
        store.flushSync()
    }

    func testBlockedDiskReadDoesNotBlockTheMainActor() async throws {
        let entered = expectation(description: "background read")
        let gate = DispatchSemaphore(value: 0)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let snapshot = try encoder.encode(CommandFile(commands: [StoredCommand(text: "fixture", count: 1, lastUsed: Date())]))
        let store = CommandStore(baseDir: try temporary(), privacy: privacy, fileReader: { _ in
            XCTAssertFalse(Thread.isMainThread)
            entered.fulfill()
            guard gate.wait(timeout: .now() + 5) == .success else { throw BoundedFileIO.Failure.invalidFile }
            return snapshot
        })
        let loading = Task { await store.commands(for: "/fixture") }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertTrue(Thread.isMainThread)
        gate.signal()
        let commands = await loading.value
        XCTAssertEqual(commands.first?.text, "fixture")
    }

    func testHistoryHandleAndPendingCachesAreBounded() async throws {
        let manager = SessionHistoryManager(baseDir: try temporary(), privacy: privacy)
        for _ in 0..<50 { manager.appendData(Data("small".utf8), for: UUID()) }
        let counts = await manager.cacheCounts()
        XCTAssertLessThanOrEqual(counts.handles, 8)
        XCTAssertLessThanOrEqual(counts.pending, 8)
        manager.flushSync()
    }

    func testCanonicalCacheKeysPreserveChangesAcrossEquivalentPaths() async throws {
        let store = CommandStore(baseDir: try temporary(), privacy: privacy)
        store.recordCommand("first", in: "/fixture/")
        store.recordCommand("second", in: "/fixture/child/..")
        let commands = await store.commands(for: "/fixture")
        XCTAssertEqual(Set(commands.map(\.text)), ["first", "second"])
        let counts = await store.cacheCounts()
        XCTAssertEqual(counts.directories, 1)
        store.flushSync()
    }

    func testStorageRootSymlinksCannotRedirectWrites() async throws {
        let root = try temporary()
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("storage")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertThrowsError(try BoundedFileIO.writePrivate(Data("private".utf8), to: link.appendingPathComponent("file")))
        let commands = CommandStore(baseDir: link, privacy: privacy)
        commands.recordCommand("should not persist", in: "/fixture")
        let loaded = await commands.commands(for: "/fixture")
        XCTAssertTrue(loaded.isEmpty)
        commands.flushSync()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    func testByteBudgetsEvictBeforeDirectoryOrEntryCountLimits() async throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let commands = (0..<100).map { StoredCommand(text: "fixture \($0) " + String(repeating: "x", count: 15_900), count: 1, lastUsed: .distantPast) }
        let data = try encoder.encode(CommandFile(commands: commands))
        let store = CommandStore(baseDir: try temporary(), privacy: privacy, fileReader: { _ in data })
        for index in 0..<10 { _ = await store.commands(for: "/fixture/\(index)") }
        let counts = await store.cacheCounts()
        XCTAssertLessThan(counts.directories, 10)
        XCTAssertLessThanOrEqual(counts.bytes, 8 * 1024 * 1024)
        let ranker = AutocompleteRanker()
        for index in 0..<200 {
            _ = ranker.rank(input: "fi", commands: [StoredCommand(text: "fixture \(index) " + String(repeating: "x", count: 15_900), count: 1, lastUsed: .distantPast)])
        }
        XCTAssertLessThan(ranker.cachedCommandCount, 200)
        XCTAssertLessThanOrEqual(ranker.cachedBytes, AutocompleteRanker.maxCacheBytes)
    }

    func testCorruptCountersCannotOverflowOnRecord() async throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(CommandFile(commands: [StoredCommand(text: "saturated", count: Int.max, lastUsed: .distantPast)]))
        let store = CommandStore(baseDir: try temporary(), privacy: privacy, fileReader: { _ in data })
        store.recordCommand("saturated", in: "/fixture")
        let commands = await store.commands(for: "/fixture")
        XCTAssertEqual(commands.first?.count, Int.max)
        store.flushSync()
    }

    func testRankerCacheStaysBoundedAcrossTenThousandCommands() {
        let ranker = AutocompleteRanker()
        for index in 0..<10_000 {
            _ = ranker.rank(input: "fi", commands: [StoredCommand(text: "fixture \(index)", count: 1, lastUsed: .distantPast)])
        }
        XCTAssertLessThanOrEqual(ranker.cachedCommandCount, AutocompleteRanker.maxCachedCommands)
        XCTAssertLessThanOrEqual(ranker.cachedBytes, AutocompleteRanker.maxCacheBytes)
        let result = ranker.rank(input: "fi", commands: [StoredCommand(text: "fixture 0", count: 2, lastUsed: .distantPast)])
        XCTAssertEqual(result.first?.command, "fixture 0")
    }
}
