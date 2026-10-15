import Foundation

// One serial queue owns I/O; a lock protects the latest pending snapshot.
nonisolated final class SessionFileStore: @unchecked Sendable {
    private let url: URL
    private let legacyDefaults: UserDefaults?
    private let queue = DispatchQueue(label: "com.notchly.SessionPersistence")
    private let lock = NSLock()
    private var pending: (SessionPersistence.Store, @Sendable (Result<Void, Error>) -> Void)?
    private var scheduledDrainId: UUID?
    private let writer: (SessionPersistence.Store, URL) throws -> Void

    init(url: URL = SessionPersistence.fileURL, legacyDefaults: UserDefaults? = .standard,
         writer: @escaping (SessionPersistence.Store, URL) throws -> Void = {
             try SessionPersistence.save($0.sessions, activeSessionId: $0.activeSessionId, to: $1)
         }) {
        self.url = url
        self.legacyDefaults = legacyDefaults
        self.writer = writer
    }

    func load() async -> Result<SessionPersistence.Store?, Error> {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: Result {
                    try SessionPersistence.load(from: self.url) ?? self.legacyDefaults.flatMap { try SessionPersistence.legacyStore(in: $0, backupAt: self.url) }
                })
            }
        }
    }

    func save(_ snapshot: SessionPersistence.Store, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        lock.lock()
        pending = (snapshot, completion)
        if scheduledDrainId == nil {
            let id = UUID()
            scheduledDrainId = id
            queue.async { self.drain(id) }
        }
        lock.unlock()
    }

    func saveDurably(_ snapshot: SessionPersistence.Store,
                     completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        lock.lock()
        // Invalidate older coalesced work. Later snapshots must run after this barrier.
        pending = nil
        scheduledDrainId = nil
        queue.async {
            completion(Result { try self.writer(snapshot, self.url) })
        }
        lock.unlock()
    }

    func eraseRecoveryBackups() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                continuation.resume(with: Result {
                    try PrivacyDataDeletion.erase(in: self.url.deletingLastPathComponent(), scope: .recoveryBackups)
                })
            }
        }
    }

    func flushSync() { queue.sync {} }

    private func drain(_ id: UUID) {
        lock.lock()
        guard scheduledDrainId == id else { lock.unlock(); return }
        let next = pending
        pending = nil
        scheduledDrainId = nil
        lock.unlock()
        if let next { next.1(Result { try writer(next.0, url) }) }
    }
}
