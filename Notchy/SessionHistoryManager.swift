import AppKit
import Foundation
import Darwin

// Mutable state is confined to the serial I/O queue.
nonisolated final class SessionHistoryManager: @unchecked Sendable {
    static let shared = SessionHistoryManager()
    static let maxFileSize = 5 * 1024 * 1024
    static let keepSize = 3 * 1024 * 1024
    private static let maxOpenHandles = 8
    private let privacy: PrivacyPreferences
    private var privacyEpoch: UUID
    private var privacyObserver: NSObjectProtocol?
    private let baseDir: URL
    private let historyReader: (URL) throws -> Data
    private let queue = DispatchQueue(label: "com.notchly.SessionHistory")
    private let queueKey = DispatchSpecificKey<Bool>()
    private var terminateObserver: NSObjectProtocol?
    private struct PendingWrite {
        var data: Data
        var timer: DispatchSourceTimer
    }
    private var pendingWrites: [UUID: PendingWrite] = [:]
    private var openHandles: [UUID: FileHandle] = [:]
    private var handleAccessOrder: [UUID] = []

    init(baseDir: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".notchly/history"),
         privacy: PrivacyPreferences = .shared,
         historyReader: @escaping (URL) throws -> Data = {
             try BoundedFileIO.read(at: $0, maxBytes: maxFileSize, tail: true, privateFile: true)
         }) {
        self.baseDir = baseDir
        self.historyReader = historyReader
        self.privacy = privacy
        self.privacyEpoch = privacy.snapshot.historyEpoch
        privacyObserver = NotificationCenter.default.addObserver(forName: .notchlyPrivacyChanged, object: privacy, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.synchronizePrivacy() }
        }
        queue.setSpecific(key: queueKey, value: true)
        queue.async { try? BoundedFileIO.prepareDirectory(baseDir) }
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.flushSync() }
    }

    deinit {
        flushSync()
        if let token = terminateObserver { NotificationCenter.default.removeObserver(token) }
        if let token = privacyObserver { NotificationCenter.default.removeObserver(token) }
    }

    func logPath(for sessionId: UUID) -> URL { baseDir.appendingPathComponent("\(sessionId.uuidString).log") }

    func appendData(_ data: Data, for sessionId: UUID) {
        let policy = privacy.snapshot
        guard policy.values.terminalOutput, !data.isEmpty else { return }
        let chunk = data.count > Self.maxFileSize ? BoundedFileIO.cleanTail(data, maxBytes: Self.keepSize) : data
        queue.async { [self] in
            synchronizePrivacy()
            guard policy.historyEpoch == privacyEpoch else { return }
            if pendingWrites[sessionId] == nil {
                if pendingWrites.count >= Self.maxOpenHandles, let oldest = pendingWrites.keys.first {
                    flushPending(for: oldest)
                }
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + .milliseconds(250))
                timer.setEventHandler { [weak self] in self?.flushPending(for: sessionId) }
                timer.resume()
                pendingWrites[sessionId] = PendingWrite(data: Data(), timer: timer)
            }
            pendingWrites[sessionId]!.data.append(chunk)
            if pendingWrites[sessionId]!.data.count >= 32 * 1024 { flushPending(for: sessionId) }
        }
    }

    private func flushPending(for sessionId: UUID) {
        synchronizePrivacy()
        guard let pending = pendingWrites.removeValue(forKey: sessionId) else { return }
        pending.timer.cancel()
        let path = logPath(for: sessionId)
        do {
            let handle = try handle(for: sessionId, path: path)
            let size = try handle.seekToEnd()
            if size + UInt64(pending.data.count) > UInt64(Self.maxFileSize) {
                var tail = try BoundedFileIO.read(at: path, maxBytes: Self.keepSize, tail: true, privateFile: true)
                tail.append(pending.data)
                let bounded = BoundedFileIO.cleanTail(tail, maxBytes: Self.keepSize)
                closeHandle(for: sessionId)
                try BoundedFileIO.writePrivate(bounded, to: path)
            } else {
                try handle.write(contentsOf: pending.data)
            }
        } catch {
            closeHandle(for: sessionId)
            NSLog("Notchly: history write failed for \(sessionId): \(error)")
        }
    }

    func readHistoryAsync(for sessionId: UUID, completion: @escaping (Result<String, Error>) -> Void) {
        readHistoryAsync(for: [sessionId], completion: completion)
    }

    func readHistoryAsync(for paneIds: [UUID], completion: @escaping (Result<String, Error>) -> Void) {
        let epoch = privacy.snapshot.historyEpoch
        queue.async { [self] in
            synchronizePrivacy()
            guard epoch == privacyEpoch, !privacy.snapshot.isErasing else { DispatchQueue.main.async { completion(.failure(CancellationError())) }; return }
            var parts: [String] = []
            var failure: Error?
            for paneId in paneIds {
                flushPending(for: paneId)
                do {
                    let data = try historyReader(logPath(for: paneId))
                    let stripped = Self.stripAnsi(String(decoding: data, as: UTF8.self))
                    if !stripped.isEmpty { parts.append(stripped) }
                } catch {
                    let error = error as NSError
                    if error.domain != NSPOSIXErrorDomain || error.code != Int(ENOENT) { failure = error }
                }
            }
            let joined = parts.joined(separator: "\n────────\n")
            let result: Result<String, Error> = failure.map { .failure($0) } ?? .success(joined)
            DispatchQueue.main.async {
                completion(self.privacy.snapshot.historyEpoch == epoch ? result : .failure(CancellationError()))
            }
        }
    }

    func readRecentHistoryAsync(for paneId: UUID, completion: @escaping (Result<String, Error>) -> Void) {
        let policy = privacy.snapshot
        guard policy.values.terminalOutput, !policy.isErasing else {
            DispatchQueue.main.async { completion(.success("")) }
            return
        }
        queue.async { [self] in
            synchronizePrivacy()
            guard privacy.snapshot.values.terminalOutput, !privacy.snapshot.isErasing,
                  privacyEpoch == policy.historyEpoch else {
                DispatchQueue.main.async { completion(.failure(CancellationError())) }
                return
            }
            flushPending(for: paneId)
            let result: Result<String, Error>
            do {
                let data = try BoundedFileIO.read(at: logPath(for: paneId), maxBytes: 64 * 1024, tail: true,
                                                  discardLeadingLine: true, privateFile: true)
                result = .success(Self.recentDisplayText(data))
            } catch {
                let nsError = error as NSError
                result = nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) ? .success("") : .failure(error)
            }
            DispatchQueue.main.async {
                let current = self.privacy.snapshot
                completion(current.historyEpoch == policy.historyEpoch && current.values.terminalOutput && !current.isErasing
                           ? result : .failure(CancellationError()))
            }
        }
    }

    static func recentDisplayText(_ data: Data) -> String {
        let bounded = BoundedFileIO.cleanTail(data, maxBytes: 64 * 1024)
        return stripAnsi(String(decoding: bounded, as: UTF8.self))
            .components(separatedBy: "\n").suffix(300)
            .map(ShellSafety.sanitizeForDisplay).joined(separator: "\n")
    }

    func deleteHistory(for sessionId: UUID) {
        queue.async { [self] in
            pendingWrites.removeValue(forKey: sessionId)?.timer.cancel()
            closeHandle(for: sessionId)
            try? FileManager.default.removeItem(at: logPath(for: sessionId))
        }
    }

    func flushSync() {
        if DispatchQueue.getSpecific(key: queueKey) == true { closeAllHandles() }
        else { queue.sync { closeAllHandles() } }
    }

    private func closeAllHandles() {
        for sessionId in Array(pendingWrites.keys) { flushPending(for: sessionId) }
        for handle in openHandles.values { try? handle.close() }
        openHandles.removeAll()
        handleAccessOrder.removeAll()
    }

    private func handle(for sessionId: UUID, path: URL) throws -> FileHandle {
        if let existing = openHandles[sessionId] { touchHandle(sessionId); return existing }
        try BoundedFileIO.prepareDirectory(baseDir)
        let descriptor = Darwin.open(path.path, O_WRONLY | O_CREAT | O_NONBLOCK | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw BoundedFileIO.Failure.invalidFile }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            try? handle.close()
            throw BoundedFileIO.Failure.invalidFile
        }
        guard fchmod(descriptor, 0o600) == 0 else { try? handle.close(); throw BoundedFileIO.Failure.writeFailed }
        openHandles[sessionId] = handle
        touchHandle(sessionId)
        while handleAccessOrder.count > Self.maxOpenHandles { closeHandle(for: handleAccessOrder[0]) }
        return handle
    }

    private func synchronizePrivacy() {
        let epoch = privacy.snapshot.historyEpoch
        guard epoch != privacyEpoch else { return }
        discardPendingData()
        privacyEpoch = epoch
    }

    private func discardPendingData() {
        for pending in pendingWrites.values { pending.timer.cancel() }
        pendingWrites.removeAll()
        for id in Array(openHandles.keys) { closeHandle(for: id) }
    }

    func eraseStoredData() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.discardPendingData()
                self.privacyEpoch = self.privacy.snapshot.historyEpoch
                continuation.resume(with: Result { try PrivacyDataDeletion.erase(in: self.baseDir, scope: .history) })
            }
        }
    }

    private func touchHandle(_ sessionId: UUID) {
        handleAccessOrder.removeAll { $0 == sessionId }
        handleAccessOrder.append(sessionId)
    }

    private func closeHandle(for sessionId: UUID) {
        try? openHandles.removeValue(forKey: sessionId)?.close()
        handleAccessOrder.removeAll { $0 == sessionId }
    }

    func cacheCounts() async -> (handles: Int, pending: Int) {
        await withCheckedContinuation { continuation in
            queue.async { self.synchronizePrivacy(); continuation.resume(returning: (self.openHandles.count, self.pendingWrites.count)) }
        }
    }

    static func stripAnsi(_ text: String) -> String {
        var result = text
        // CSI sequences: ESC [ ... letter
        result = result.replacingOccurrences(of: "\\x1b\\[[0-9;?]*[a-zA-Z]", with: "", options: .regularExpression)
        // OSC sequences: ESC ] ... BEL or ST
        result = result.replacingOccurrences(of: "\\x1b\\][^\u{07}\u{1b}]*[\u{07}]", with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: "\\x1b\\][^\u{07}\u{1b}]*\\x1b\\\\", with: "", options: .regularExpression)
        // Single ESC + character
        result = result.replacingOccurrences(of: "\\x1b[()][AB012]", with: "", options: .regularExpression)
        // Bare ESC sequences
        result = result.replacingOccurrences(of: "\\x1b[>=]", with: "", options: .regularExpression)
        return result
    }
}


nonisolated struct RecentOutputCache: Sendable {
    private var values: [UUID: String] = [:]
    private var order: [UUID] = []
    private let limit: Int

    init(limit: Int = 16) { self.limit = max(1, min(limit, 16)) }
    subscript(pane: UUID) -> String? { values[pane] }

    mutating func set(_ text: String, for pane: UUID) {
        remove(pane)
        guard !text.isEmpty else { return }
        values[pane] = text
        order.append(pane)
        while order.count > limit { remove(order[0]) }
    }

    mutating func remove(_ pane: UUID) {
        values.removeValue(forKey: pane)
        order.removeAll { $0 == pane }
    }

    mutating func clear() {
        values.removeAll()
        order.removeAll()
    }
}
