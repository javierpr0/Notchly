import Foundation

// One serial queue owns I/O; a lock protects the latest pending snapshot.
nonisolated final class SessionFileStore: @unchecked Sendable {
    private let url: URL
    private let legacyDefaults: UserDefaults?
    private let queue = DispatchQueue(label: "com.notchly.SessionPersistence")
    private let lock = NSLock()
    private var pending: (SessionPersistence.Store, @Sendable (Result<Void, Error>) -> Void)?
    private var scheduled = false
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
        let start = !scheduled
        scheduled = true
        lock.unlock()
        if start { queue.async { self.drain() } }
    }

    func flushSync() { queue.sync {} }

    private func drain() {
        while true {
            lock.lock()
            guard let next = pending else {
                scheduled = false
                lock.unlock()
                return
            }
            pending = nil
            lock.unlock()
            next.1(Result { try writer(next.0, url) })
        }
    }
}
