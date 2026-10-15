import Foundation
import Darwin

nonisolated enum SessionPersistenceError: LocalizedError {
    case unsupportedVersion(Int)
    case invalidStoreFile

    var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version):
            return "Session store version \(version) is incompatible; the original file has been preserved."
        case .invalidStoreFile:
            return "Session storage requires a regular file in a private directory."
        }
    }
}

/// Versioned envelope for the on-disk session store. Bump `currentVersion`
/// and add a migration step in `load` whenever a non-additive shape change
/// ships — otherwise decoding fails wholesale and every tab is lost.
nonisolated struct PersistedSessionsFile: Codable, Sendable {
    static let currentVersion = 1

    var version: Int = PersistedSessionsFile.currentVersion
    var sessions: [PersistedSession]
    var activeSessionId: UUID?
}

/// File-backed persistence for sessions, written atomically on every change.
/// Replaces the old UserDefaults blob (a crash could lose up to the whole
/// debounce window plus cfprefsd's async flush). The legacy blob is still
/// readable so existing installs migrate transparently on first launch.
///
/// Pure Foundation: the format and recovery rules are unit-testable.
nonisolated enum SessionPersistence {

    private struct VersionHeader: Decodable {
        let version: Int
    }

    /// A decoded store ready to be applied to the session list.
    struct Store: Sendable {
        var sessions: [PersistedSession]
        var activeSessionId: UUID?
        var queueRecoveryBackupURL: URL? = nil
    }

    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".notchly", isDirectory: true)
            .appendingPathComponent("sessions.json")
    }

    // MARK: - Saving

    /// Writes the store atomically (temp file + rename) so a crash mid-write
    /// can never leave a half-written blob behind.
    static func save(_ sessions: [PersistedSession], activeSessionId: UUID?,
                     to url: URL = SessionPersistence.fileURL) throws {
        let envelope = PersistedSessionsFile(sessions: sessions, activeSessionId: activeSessionId)
        let data = try JSONEncoder().encode(envelope)
        try prepareDirectory(for: url)
        if FileManager.default.fileExists(atPath: url.path) {
            try protectFile(at: url)
            try checkVersion(in: Data(contentsOf: url))
        }
        try writePrivateData(data, to: url)
    }

    // MARK: - Loading

    /// Loads the store from disk. Returns nil when the file is missing or
    /// undecodable; an undecodable file is first backed up beside itself with
    /// a timestamp instead of being clobbered by the next save.
    static func load(from url: URL = SessionPersistence.fileURL,
                     queueBackup: (Data, URL) throws -> URL = backUpQueueStore) throws -> Store? {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw BoundedFileIO.posixError(at: url) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw BoundedFileIO.posixError(at: url) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw SessionPersistenceError.invalidStoreFile }
        try prepareDirectory(for: url)
        try protectFile(at: url)
        let backups = try FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(),
                                                                 includingPropertiesForKeys: nil)
        for backup in backups where backup.lastPathComponent.hasPrefix("sessions.corrupt-") || backup.lastPathComponent.hasPrefix("sessions.queue-recovery-") {
            try protectFile(at: backup)
        }
        let data = try handle.readToEnd() ?? Data()
        try checkVersion(in: data)
        let envelope: PersistedSessionsFile
        do {
            envelope = try JSONDecoder().decode(PersistedSessionsFile.self, from: data)
        } catch {
            try backUpCorruptFile(data, at: url)
            return nil
        }
        var store = applyMigrations(envelope)
        if envelope.sessions.contains(where: { $0.taskQueue?.needsRecoveryBackup == true }) {
            store?.queueRecoveryBackupURL = try queueBackup(data, url)
        }
        return store
    }

    /// Reads the pre-file storage layout (`persistedSessions` data blob +
    /// `activeSessionId` string in UserDefaults). Used as a migration source;
    /// returns nil when nothing was stored there.
    static func legacyStore(in defaults: UserDefaults,
                            sessionsKey: String = "persistedSessions",
                            activeKey: String = "activeSessionId",
                            backupAt url: URL = SessionPersistence.fileURL) throws -> Store? {
        guard let data = defaults.data(forKey: sessionsKey) else { return nil }
        guard let sessions = try? JSONDecoder().decode([PersistedSession].self, from: data) else {
            return nil
        }
        let activeId = defaults.string(forKey: activeKey).flatMap(UUID.init(uuidString:))
        var store = Store(sessions: sessions, activeSessionId: activeId)
        if sessions.contains(where: { $0.taskQueue?.needsRecoveryBackup == true }) {
            try prepareDirectory(for: url)
            store.queueRecoveryBackupURL = try backUpQueueStore(data, at: url)
        }
        return store
    }

    // MARK: - Migration

    private static func applyMigrations(_ envelope: PersistedSessionsFile) -> Store? {
        switch envelope.version {
        case PersistedSessionsFile.currentVersion:
            let knownIds = Set(envelope.sessions.map(\.id))
            let activeId = envelope.activeSessionId.flatMap { knownIds.contains($0) ? $0 : nil }
            return Store(sessions: envelope.sessions, activeSessionId: activeId ?? envelope.sessions.first?.id)
        default:
            // Future versions: migrate forward step by step here.
            return nil
        }
    }

    private static func checkVersion(in data: Data) throws {
        if let header = try? JSONDecoder().decode(VersionHeader.self, from: data),
           header.version != PersistedSessionsFile.currentVersion {
            throw SessionPersistenceError.unsupportedVersion(header.version)
        }
    }

    private static func prepareDirectory(for url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw SessionPersistenceError.invalidStoreFile
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    private static func protectFile(at url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw SessionPersistenceError.invalidStoreFile
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func writePrivateData(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".sessions-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: temporary)
        }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(temporary.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func backUpQueueStore(_ data: Data, at url: URL) throws -> URL {
        let backupURL = url.deletingLastPathComponent()
            .appendingPathComponent("sessions.queue-recovery-\(UUID().uuidString).json")
        try writePrivateData(data, to: backupURL)
        return backupURL
    }

    private static func backUpCorruptFile(_ data: Data, at url: URL) throws {
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let backupURL = url.deletingLastPathComponent()
            .appendingPathComponent("sessions.corrupt-\(stamp)-\(UUID().uuidString).json")
        try writePrivateData(data, to: backupURL)
    }
}
