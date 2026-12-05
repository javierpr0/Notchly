import Foundation
import SQLite3
import Darwin

nonisolated struct ExternalSessionMetadata: Identifiable, Equatable, Sendable {
    let id: ExternalConversationID
    let directory: String
    let title: String
    let updatedAt: Date
    let archived: Bool

    static func make(provider: AgentProvider, id: String, directory: String, title: String,
                     updatedAt: Date, archived: Bool) -> Self? {
        let identity = ExternalConversationID(provider: provider, sessionID: id)
        guard identity.isValid, directory.hasPrefix("/"), directory.utf8.count <= 4096,
              !directory.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              updatedAt.timeIntervalSince1970.isFinite, updatedAt.timeIntervalSince1970 >= 0 else { return nil }
        let clean = ShellSafety.sanitizeForDisplay(String(title.prefix(256)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Self(id: identity, directory: directory, title: clean.isEmpty ? id : clean,
                    updatedAt: updatedAt, archived: archived)
    }
}

nonisolated struct ExternalSessionRoots: Sendable {
    static func canonical(_ url: URL) -> URL {
        guard let resolved = realpath(url.path, nil) else {
            let parent = url.deletingLastPathComponent()
            guard parent.path != url.path, !url.lastPathComponent.isEmpty else { return url }
            return canonical(parent).appendingPathComponent(url.lastPathComponent)
        }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved))
    }

    let claude: URL
    let codex: URL
    let openCode: URL
    let hermes: URL

    init(home: URL, environment: [String: String] = [:]) {
        let home = Self.canonical(home)
        func configured(_ key: String, fallback: URL) -> URL {
            if let path = environment[key], path.hasPrefix("/") { return Self.canonical(URL(fileURLWithPath: path)) }
            return Self.canonical(fallback)
        }
        claude = configured("CLAUDE_CONFIG_DIR", fallback: home.appendingPathComponent(".claude"))
        codex = configured("CODEX_HOME", fallback: home.appendingPathComponent(".codex"))
        openCode = configured("XDG_DATA_HOME", fallback: home.appendingPathComponent(".local/share")).appendingPathComponent("opencode")
        hermes = configured("HERMES_HOME", fallback: home.appendingPathComponent(".hermes"))
    }
    func storageRoot(for provider: AgentProvider) -> URL? {
        switch provider {
        case .claude: return claude
        case .codex: return codex
        case .openCode: return openCode.deletingLastPathComponent()
        case .hermes: return hermes
        default: return nil
        }
    }

}

nonisolated struct ExternalSessionPage: Sendable {
    let sessions: [ExternalSessionMetadata]
    let total: Int
    let nextOffset: Int?
    let truncated: Bool
    let unavailableProviders: Set<AgentProvider>
    let availableDirectories: Set<String>
    let references: [ExternalConversationID: ExternalConversationReference]
}

actor ExternalSessionIndex {
    static let supportedProviders: [AgentProvider] = [.claude, .codex, .openCode, .hermes]
    private static let maxRecords = 2_500 // per provider
    private static let maxVisited = 50_000

    private struct Stamp: Equatable {
        let modified: Date
        let size: Int
        let inode: UInt64
        let device: Int32

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  let size = Int(exactly: info.st_size), size >= 0 else { return nil }
            self.size = size
            modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
            inode = UInt64(info.st_ino)
            device = info.st_dev
        }
    }

    private struct CacheKey: Hashable {
        let provider: AgentProvider
        let source: URL
    }

    private struct Cached {
        let stamp: Stamp
        let wal: Stamp?
        let records: [ExternalSessionMetadata]
        let truncated: Bool
    }

    private var cache: [CacheKey: Cached] = [:]
    private var records: [ExternalSessionMetadata] = []
    private var truncated = false
    private var unavailable: Set<AgentProvider> = []
    private var currentRoots: ExternalSessionRoots?
    private(set) var parsedSources = 0

    func clear() {
        cache.removeAll()
        records.removeAll()
        truncated = false
        unavailable.removeAll()
        parsedSources = 0
        currentRoots = nil
    }

    func refresh(roots: ExternalSessionRoots, only providerFilter: AgentProvider? = nil) throws {
        var next: [CacheKey: Cached] = [:]
        var indexed: [ExternalConversationID: ExternalSessionMetadata] = [:]
        var failures: Set<AgentProvider> = []
        var limited = false
        var parsed = 0

        for provider in Self.supportedProviders where providerFilter == nil || provider == providerFilter {
            try Task.checkCancellation()
            let providerStart = indexed.count
            var sourceCount = 0
            let sources: [(URL, Bool)]
            switch provider {
            case .claude:
                sources = files(in: roots.claude.appendingPathComponent("projects"), ext: "jsonl",
                                depth: 2, limited: &limited, failed: &failures, provider: provider).map { ($0, false) }
            case .codex:
                if let db = newestCodexDB(roots.codex, limited: &limited) {
                    sources = [(db, true)]
                } else {
                    let active = files(in: roots.codex.appendingPathComponent("sessions"), ext: "jsonl",
                                       depth: 5, limited: &limited, failed: &failures, provider: provider)
                    let archived = files(in: roots.codex.appendingPathComponent("archived_sessions"), ext: "jsonl",
                                         depth: 5, limited: &limited, failed: &failures, provider: provider)
                    sources = (active + archived).map { ($0, false) }
                }
            case .openCode:
                let db = roots.openCode.appendingPathComponent("opencode.db")
                if Stamp(db) != nil { sources = [(db, true)] }
                else {
                    sources = files(in: roots.openCode.appendingPathComponent("storage/session"), ext: "json",
                                    depth: 2, limited: &limited, failed: &failures, provider: provider).map { ($0, false) }
                }
            case .hermes:
                let db = roots.hermes.appendingPathComponent("state.db")
                sources = Stamp(db) == nil ? [] : [(db, true)]
            default: continue
            }

            for (url, database) in sources {
                try Task.checkCancellation()
                if indexed.count - providerStart >= Self.maxRecords || sourceCount >= Self.maxRecords { limited = true; break }
                sourceCount += 1
                guard url.path == ExternalSessionRoots.canonical(url).path,
                      let stamp = Stamp(url) else { failures.insert(provider); continue }
                let wal = database ? Stamp(URL(fileURLWithPath: url.path + "-wal")) : nil
                let key = CacheKey(provider: provider, source: url)
                let item: Cached
                if let saved = cache[key], saved.stamp == stamp, saved.wal == wal {
                    item = saved
                } else {
                    do {
                        let found: ([ExternalSessionMetadata], Bool)
                        if database {
                            found = try ExternalSessionDatabase.read(url, provider: provider, limit: Self.maxRecords)
                        } else {
                            found = ([try ExternalSessionFile.read(url, provider: provider, modified: stamp.modified)].compactMap { $0 }, false)
                        }
                        parsed += 1
                        item = Cached(stamp: stamp, wal: wal, records: found.0, truncated: found.1)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        failures.insert(provider)
                        continue
                    }
                }
                next[key] = item
                limited = limited || item.truncated
                for record in item.records {
                    if let old = indexed[record.id], old.updatedAt >= record.updatedAt { continue }
                    if indexed[record.id] == nil && indexed.count - providerStart >= Self.maxRecords { limited = true; break }
                    indexed[record.id] = record
                }
            }
        }

        try Task.checkCancellation()
        records = indexed.values.sorted {
            $0.updatedAt == $1.updatedAt
                ? ($0.id.provider.rawValue, $0.id.sessionID) < ($1.id.provider.rawValue, $1.id.sessionID)
                : $0.updatedAt > $1.updatedAt
        }
        cache = next
        truncated = limited
        unavailable = failures
        parsedSources = parsed
        currentRoots = roots
    }

    func reference(for id: ExternalConversationID) -> ExternalConversationReference? {
        guard let record = records.first(where: { $0.id == id }),
              let root = currentRoots?.storageRoot(for: id.provider) else { return nil }
        let reference = ExternalConversationReference(id: id, directory: record.directory, storageRoot: root.path)
        return reference.isValid ? reference : nil
    }

    func source(for reference: ExternalConversationReference) -> URL? {
        guard self.reference(for: reference.id) == reference else { return nil }
        let candidates = cache.filter { key, value in
            key.provider == reference.id.provider && value.records.contains {
                $0.id == reference.id && $0.directory == reference.directory
            }
        }.map(\.key.source)
        return candidates.count == 1 ? candidates.first : nil
    }

    func verify(_ reference: ExternalConversationReference, roots: ExternalSessionRoots) throws -> Bool {
        let previous = (cache, records, truncated, unavailable, parsedSources, currentRoots)
        defer {
            cache = previous.0
            records = previous.1
            truncated = previous.2
            unavailable = previous.3
            parsedSources = previous.4
            currentRoots = previous.5
        }
        try refresh(roots: roots, only: reference.id.provider)
        return self.reference(for: reference.id) == reference
    }

    func page(provider: AgentProvider? = nil, project: String? = nil, query: String = "",
              offset: Int = 0, limit: Int = 50) -> ExternalSessionPage {
        let needle = String(query.prefix(256)).trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = records.filter {
            (provider == nil || $0.id.provider == provider) &&
            (project == nil || $0.directory == project) &&
            (needle.isEmpty || $0.title.localizedCaseInsensitiveContains(needle) ||
             $0.directory.localizedCaseInsensitiveContains(needle) || $0.id.sessionID.localizedCaseInsensitiveContains(needle))
        }
        let start = min(max(0, offset), filtered.count)
        let end = min(filtered.count, start + min(max(1, limit), 100))
        let page = Array(filtered[start..<end])
        let directories = Set(page.map(\.directory)).filter {
            var folder: ObjCBool = false
            return FileManager.default.fileExists(atPath: $0, isDirectory: &folder) && folder.boolValue
        }
        let references: [ExternalConversationID: ExternalConversationReference] = Dictionary(uniqueKeysWithValues: page.compactMap { item in
            guard let root = currentRoots?.storageRoot(for: item.id.provider) else { return nil }
            let ref = ExternalConversationReference(id: item.id, directory: item.directory, storageRoot: root.path)
            return ref.isValid ? (item.id, ref) : nil
        })
        return ExternalSessionPage(sessions: page, total: filtered.count,
                                   nextOffset: end < filtered.count ? end : nil,
                                   truncated: truncated, unavailableProviders: unavailable,
                                   availableDirectories: Set(directories), references: references)
    }

    private func files(in root: URL, ext: String, depth: Int, limited: inout Bool,
                       failed: inout Set<AgentProvider>, provider: AgentProvider) -> [URL] {
        var info = stat()
        guard lstat(root.path, &info) == 0 else {
            if errno != ENOENT { failed.insert(provider) }
            return []
        }
        guard info.st_mode & S_IFMT == S_IFDIR, root.path == ExternalSessionRoots.canonical(root).path else { failed.insert(provider); return [] }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        var scanFailed = false
        guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                           options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                           errorHandler: { _, _ in scanFailed = true; return true }) else {
            failed.insert(provider); return []
        }
        var result: [(URL, Date)] = []
        var visited = 0
        for case let url as URL in entries {
            if Task.isCancelled { break }
            visited += 1
            if visited > Self.maxVisited { limited = true; break }
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { scanFailed = true; continue }
            if values.isSymbolicLink == true { entries.skipDescendants(); continue }
            if values.isDirectory == true {
                if entries.level >= depth || url.lastPathComponent == "subagents" { entries.skipDescendants() }
            } else if values.isRegularFile == true && url.pathExtension == ext {
                result.append((url, values.contentModificationDate ?? .distantPast))
            }
        }
        if scanFailed { failed.insert(provider) }
        if result.count > Self.maxRecords { limited = true }
        return result.sorted { $0.1 == $1.1 ? $0.0.path < $1.0.path : $0.1 > $1.1 }
            .prefix(Self.maxRecords).map(\.0)
    }

    private func newestCodexDB(_ root: URL, limited: inout Bool) -> URL? {
        let root = ExternalSessionRoots.canonical(root)
        guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                           options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { return nil }
        var best: (Int, URL)?
        var visited = 0
        for case let url as URL in entries {
            if Task.isCancelled { break }
            visited += 1
            if visited > Self.maxVisited { limited = true; break }
            let name = url.lastPathComponent
            guard name.hasPrefix("state_"), name.hasSuffix(".sqlite"),
                  let version = Int(name.dropFirst(6).dropLast(7)), version >= 0, Stamp(url) != nil else { continue }
            if version > (best?.0 ?? -1) { best = (version, url) }
        }
        return best?.1
    }
}

nonisolated enum ExternalSessionFile {
    static func read(_ url: URL, provider: AgentProvider, modified: Date) throws -> ExternalSessionMetadata? {
        if provider == .openCode {
            let data = try BoundedFileIO.read(at: url, maxBytes: 256 * 1024, checkCancellation: { try Task.checkCancellation() })
            guard let row = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            let time = row["time"] as? [String: Any]
            let updated = (time?["updated"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } ?? modified
            return ExternalSessionMetadata.make(provider: provider, id: row["id"] as? String ?? "",
                directory: row["directory"] as? String ?? "", title: row["title"] as? String ?? "",
                updatedAt: updated, archived: (time?["archived"] as? NSNumber)?.doubleValue ?? 0 > 0)
        }

        let prefix = try BoundedFileIO.read(at: url, maxBytes: 256 * 1024, allowPrefix: true, checkCancellation: { try Task.checkCancellation() })
        let tail = try BoundedFileIO.read(at: url, maxBytes: 64 * 1024, tail: true, discardLeadingLine: true,
                                          checkCancellation: { try Task.checkCancellation() })
        var id = "", directory = "", title = ""
        var updated = modified
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let alternate = ISO8601DateFormatter()
        for data in [prefix, tail] {
            for line in data.split(separator: 10) {
                try Task.checkCancellation()
                guard let row = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
                let kind = row["type"] as? String ?? ""
                let payload = (kind == "session_meta" ? row["payload"] as? [String: Any] : row) ?? [:]
                let candidate = payload["sessionId"] as? String ?? (kind == "session_meta" ? payload["id"] as? String : nil)
                if let candidate, ExternalConversationID.valid(candidate) {
                    if id.isEmpty { id = candidate }
                    else if id != candidate { continue }
                }
                if directory.isEmpty, let cwd = payload["cwd"] as? String { directory = cwd }
                if let timestamp = (payload["timestamp"] ?? row["timestamp"]) as? String,
                   let date = formatter.date(from: timestamp) ?? alternate.date(from: timestamp) { updated = max(updated, date) }
                if let custom = row["customTitle"] as? String ?? (kind == "summary" ? row["summary"] as? String : nil) {
                    title = String(custom.prefix(256))
                } else if title.isEmpty, row["isMeta"] as? Bool != true {
                    let message: [String: Any]?
                    if kind == "user" { message = row["message"] as? [String: Any] }
                    else if kind == "response_item", let p = row["payload"] as? [String: Any], p["role"] as? String == "user" { message = p }
                    else { message = nil }
                    if let content = message?["content"],
                       let text = content as? String ?? (content as? [[String: Any]])?.compactMap({ $0["text"] as? String }).first {
                        title = String((text.split(whereSeparator: \.isNewline).first ?? "").prefix(160))
                    }
                }
            }
        }
        return ExternalSessionMetadata.make(provider: provider, id: id, directory: directory, title: title,
                                            updatedAt: updated, archived: url.pathComponents.contains("archived_sessions"))
    }
}

nonisolated enum ExternalSessionDatabase {
    enum Failure: Error { case open, schema, read }

    private final class QueryCounter { var count = 0 }

    static func withReadOnly<T>(_ url: URL, queryCount: ((Int) -> Void)? = nil, body: (OpaquePointer) throws -> T) throws -> T {
        for suffix in ["-wal", "-shm", "-journal"] {
            var info = stat()
            if lstat(url.path + suffix, &info) == 0, info.st_mode & S_IFMT != S_IFREG { throw Failure.open }
        }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db else { if let db { sqlite3_close(db) }; throw Failure.open }
        defer { sqlite3_close(db) }
        let counter = queryCount == nil ? nil : QueryCounter()
        if let counter {
            sqlite3_trace_v2(db, UInt32(SQLITE_TRACE_STMT), { _, context, _, _ in
                if let context { Unmanaged<QueryCounter>.fromOpaque(context).takeUnretainedValue().count += 1 }
                return 0
            }, Unmanaged.passUnretained(counter).toOpaque())
        }
        defer {
            if let counter {
                sqlite3_trace_v2(db, 0, nil, nil)
                queryCount?(counter.count)
            }
        }
        sqlite3_busy_timeout(db, 500)
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 8 * 1024 * 1024)
        guard sqlite3_exec(db, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF;", nil, nil, nil) == SQLITE_OK else { throw Failure.open }

        var deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        return try withUnsafeMutablePointer(to: &deadline) { pointer in
            sqlite3_progress_handler(db, 1000, { context in
                guard let context else { return 1 }
                return DispatchTime.now().uptimeNanoseconds >= context.assumingMemoryBound(to: UInt64.self).pointee ? 1 : 0
            }, pointer)
            defer { sqlite3_progress_handler(db, 0, nil, nil) }
            return try body(db)
        }
    }

    static func read(_ url: URL, provider: AgentProvider, limit: Int, queryCount: ((Int) -> Void)? = nil) throws -> ([ExternalSessionMetadata], Bool) {
        let limit = min(max(limit, 1), 10_000)
        return try withReadOnly(url, queryCount: queryCount) { db in
            let query = try sql(db, provider: provider, limit: limit + 1)
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw Failure.schema }
            defer { sqlite3_finalize(stmt) }
            var rows: [ExternalSessionMetadata] = []
            var count = 0
            while true {
                try Task.checkCancellation()
                let step = sqlite3_step(stmt)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { throw Failure.read }
                count += 1
                if count > limit { return (rows, true) }
                func string(_ index: Int32) -> String {
                    guard let ptr = sqlite3_column_text(stmt, index) else { return "" }
                    return String(decoding: UnsafeBufferPointer(start: ptr, count: Int(sqlite3_column_bytes(stmt, index))), as: UTF8.self)
                }
                if let item = ExternalSessionMetadata.make(provider: provider, id: string(0), directory: string(1),
                    title: string(2), updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3) / 1000),
                    archived: sqlite3_column_int(stmt, 4) != 0) { rows.append(item) }
            }
            return (rows, false)
        }
    }

    private static func columns(_ db: OpaquePointer, table: String) throws -> Set<String> {
        // Only fixed table names from the provider adapters are accepted.
        guard ["threads", "session", "sessions", "messages"].contains(table) else { throw Failure.schema }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { throw Failure.schema }
        defer { sqlite3_finalize(stmt) }
        var result: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let ptr = sqlite3_column_text(stmt, 1) { result.insert(String(cString: ptr)) }
        }
        return result
    }

    private static func sql(_ db: OpaquePointer, provider: AgentProvider, limit: Int) throws -> String {
        switch provider {
        case .codex:
            let c = try columns(db, table: "threads")
            guard Set(["id", "cwd", "title", "updated_at", "archived"]).isSubset(of: c) else { throw Failure.schema }
            let time = c.contains("updated_at_ms") ? "COALESCE(updated_at_ms, updated_at * 1000)" : "updated_at * 1000"
            return "SELECT substr(id,1,129), substr(cwd,1,4097), substr(title,1,256), \(time), archived FROM threads ORDER BY updated_at DESC, id ASC LIMIT \(limit)"
        case .openCode:
            let c = try columns(db, table: "session")
            guard Set(["id", "directory", "title", "time_updated"]).isSubset(of: c) else { throw Failure.schema }
            let archived = c.contains("time_archived") ? "COALESCE(time_archived, 0) > 0" : "0"
            return "SELECT substr(id,1,129), substr(directory,1,4097), substr(title,1,256), time_updated, \(archived) FROM session ORDER BY time_updated DESC, id ASC LIMIT \(limit)"
        case .hermes:
            let c = try columns(db, table: "sessions")
            guard Set(["id", "cwd", "title", "started_at", "last_activity_at", "ended_at", "source", "hidden", "archived", "parent_session_id", "end_reason"]).isSubset(of: c) else { throw Failure.schema }
            let messages = try columns(db, table: "messages")
            let candidates = """
                SELECT s.id,s.cwd,s.title,CAST(COALESCE(s.last_activity_at,s.ended_at,s.started_at)*1000 AS INTEGER) AS stamp,
                COALESCE(s.archived,0)<>0 AS archived FROM sessions s
                WHERE s.source='cli' AND COALESCE(s.hidden,0)=0 AND s.cwd IS NOT NULL AND s.cwd<>''
                AND NOT EXISTS (SELECT 1 FROM sessions p WHERE p.id=s.parent_session_id AND p.end_reason='compression')
                ORDER BY COALESCE(s.last_activity_at,s.ended_at,s.started_at) DESC, s.id ASC LIMIT \(limit)
                """
            let hasMessages = Set(["session_id", "role", "content", "id"]).isSubset(of: messages)
            if hasMessages {
                // Fetch fallback titles in one grouped pass for the bounded
                // candidates, instead of a correlated message query per row.
                return """
                    WITH candidates AS (\(candidates)),
                    first_user AS (
                        SELECT m.session_id, MIN(m.id) AS message_id FROM messages m
                        JOIN candidates c ON c.id=m.session_id
                        WHERE m.role='user' AND NULLIF(trim(c.title),'') IS NULL GROUP BY m.session_id
                    )
                    SELECT substr(c.id,1,129),substr(c.cwd,1,4097),
                    substr(COALESCE(NULLIF(trim(c.title),''),substr(replace(replace(m.content,char(10),' '),char(13),' '),1,160),''),1,256),
                    c.stamp,c.archived FROM candidates c
                    LEFT JOIN first_user f ON f.session_id=c.id
                    LEFT JOIN messages m ON m.id=f.message_id AND m.session_id=f.session_id
                    ORDER BY c.stamp DESC,c.id ASC
                    """
            }
            return """
                WITH candidates AS (\(candidates))
                SELECT substr(id,1,129),substr(cwd,1,4097),substr(COALESCE(NULLIF(trim(title),''),''),1,256),
                stamp,archived FROM candidates ORDER BY stamp DESC,id ASC
                """
        default: throw Failure.schema
        }
    }
}
