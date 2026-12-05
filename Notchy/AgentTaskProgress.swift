import Foundation
import SQLite3
import Darwin

nonisolated struct AgentTaskItem: Equatable, Sendable {
    enum Status: String, Sendable {
        case pending, inProgress, completed

        init?(raw: String) {
            switch raw {
            case "pending", "todo": self = .pending
            case "in_progress", "in-progress", "inProgress", "running": self = .inProgress
            case "completed", "done": self = .completed
            default: return nil
            }
        }
    }

    let text: String
    let status: Status

    init?(text: String, status: String) {
        guard let state = Status(raw: status) else { return nil }
        let value = ShellSafety.sanitizeForDisplay(String(text.prefix(300))).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        self.text = value
        self.status = state
    }
}

nonisolated struct AgentTaskSnapshot: Equatable, Sendable {
    let items: [AgentTaskItem]
    let limited: Bool
}

nonisolated struct AgentTaskParser: Sendable {
    private var snapshot: [AgentTaskItem] = []
    private var tasks: [String: AgentTaskItem] = [:]
    private var order: [String] = []
    private var creating: [String: AgentTaskItem] = [:]
    private var fromTasks = false

    var items: [AgentTaskItem] { fromTasks ? order.compactMap { tasks[$0] } : snapshot }

    mutating func accept(_ data: Data, provider: AgentProvider, sessionID: String? = nil) {
        guard data.count <= 512 * 1024,
              let record = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if let sessionID, let rowID = record["sessionId"] as? String, rowID != sessionID { return }
        if provider == .codex {
            guard let payload = record["payload"] as? [String: Any],
                  payload["type"] as? String == "function_call", payload["name"] as? String == "update_plan" else { return }
            let argument: [String: Any]?
            if let raw = payload["arguments"] as? String {
                argument = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any]
            } else { argument = payload["arguments"] as? [String: Any] }
            if let plan = argument?["plan"] as? [[String: Any]] {
                snapshot = plan.prefix(100).compactMap { AgentTaskItem(text: $0["step"] as? String ?? "", status: $0["status"] as? String ?? "") }
                fromTasks = false
            }
            return
        }
        guard provider == .claude, ["assistant", "user"].contains(record["type"] as? String ?? ""),
              record["isSidechain"] as? Bool != true,
              let message = record["message"] as? [String: Any],
              let blocks = message["content"] as? [[String: Any]] else { return }
        for block in blocks.prefix(100) {
            if block["type"] as? String == "tool_use", let input = block["input"] as? [String: Any] {
                switch block["name"] as? String {
                case "TodoWrite":
                    snapshot = (input["todos"] as? [[String: Any]] ?? []).prefix(100).compactMap {
                        AgentTaskItem(text: $0["content"] as? String ?? "", status: $0["status"] as? String ?? "")
                    }
                    fromTasks = false
                case "TaskCreate":
                    if creating.count < 100, let id = block["id"] as? String, ExternalConversationID.valid(id),
                       let item = AgentTaskItem(text: input["subject"] as? String ?? "", status: "pending") { creating[id] = item }
                case "TaskUpdate":
                    let id = input["taskId"] as? String ?? (input["taskId"] as? NSNumber)?.stringValue ?? ""
                    guard let old = tasks[id] else { continue }
                    if input["status"] as? String == "deleted" {
                        tasks.removeValue(forKey: id)
                        order.removeAll { $0 == id }
                    } else {
                        let status = AgentTaskItem.Status(raw: input["status"] as? String ?? "") ?? old.status
                        let text = input["subject"] as? String ?? old.text
                        let raw = status == .inProgress ? "in_progress" : status.rawValue
                        tasks[id] = AgentTaskItem(text: text, status: raw) ?? old
                    }
                    fromTasks = true
                default: break
                }
            } else if block["type"] as? String == "tool_result",
                      let tool = block["tool_use_id"] as? String,
                      let pending = creating.removeValue(forKey: tool),
                      block["is_error"] as? Bool != true {
                let text = block["content"] as? String ?? (block["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: " ") ?? ""
                guard let range = text.range(of: #"Task #[0-9]+ created successfully"#, options: .regularExpression),
                      let id = text[range].split(separator: "#").last?.split(separator: " ").first.map(String.init),
                      tasks[id] != nil || order.count < 100 else { continue }
                if tasks[id] == nil { order.append(id) }
                tasks[id] = pending
                fromTasks = true
            }
        }
    }
}

actor AgentProgressReader {
    private let index = ExternalSessionIndex()
    private var reference: ExternalConversationReference?
    private var source: URL?
    private var parser = AgentTaskParser()
    private var offset: UInt64 = 0
    private var inode: UInt64 = 0
    private var previousSize: UInt64 = 0
    private var modified: Date?
    private var limited = false
    private var skippingLine = false

    func clear() async {
        reference = nil
        source = nil
        parser = AgentTaskParser()
        offset = 0
        inode = 0
        previousSize = 0
        modified = nil
        limited = false
        skippingLine = false
        await index.clear()
    }

    func read(_ ref: ExternalConversationReference) async throws -> AgentTaskSnapshot? {
        guard ref.isValid, [.claude, .codex, .openCode].contains(ref.id.provider) else { return nil }
        if reference != ref || source == nil {
            await clear()
            let roots = ExternalSessionRoots(home: URL(fileURLWithPath: "/"), environment: ref.storageEnvironment)
            try await index.refresh(roots: roots, only: ref.id.provider)
            source = await index.source(for: ref)
            await index.clear()
            reference = ref
        }
        guard let source else { return nil }
        try Task.checkCancellation()
        if ref.id.provider == .openCode {
            guard source.pathExtension == "db" else { return nil }
            return try Self.openCodeTasks(source, ref: ref)
        }
        var file = source
        if ref.id.provider == .codex && source.pathExtension == "sqlite" {
            guard let rollout = try Self.codexRollout(source, ref: ref) else { return nil }
            file = rollout
        }
        guard file.pathExtension == "jsonl", file.path == ExternalSessionRoots.canonical(file).path else { return nil }
        let fd = Darwin.open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { self.source = nil; return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { return nil }
        let size = UInt64(info.st_size)
        let stamp = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        if inode != UInt64(info.st_ino) || offset > size || (size <= previousSize && modified != stamp) {
            let modified = stamp
            guard let metadata = try ExternalSessionFile.read(file, provider: ref.id.provider, modified: modified),
                  metadata.id == ref.id, metadata.directory == ref.directory else { self.source = nil; return nil }
            parser = AgentTaskParser()
            inode = UInt64(info.st_ino)
            offset = size > 1024 * 1024 ? size - 1024 * 1024 : 0
            limited = offset > 0
            skippingLine = limited
        }
        previousSize = size
        modified = stamp
        if offset == size { return AgentTaskSnapshot(items: parser.items, limited: limited) }
        try handle.seek(toOffset: offset)
        let bytes = try handle.read(upToCount: 512 * 1024) ?? Data()
        var start = bytes.startIndex
        if skippingLine {
            if let newline = bytes.firstIndex(of: 10) { start = bytes.index(after: newline); skippingLine = false }
            else { offset += UInt64(bytes.count); return AgentTaskSnapshot(items: parser.items, limited: true) }
        }
        if let end = bytes.lastIndex(of: 10), end >= start {
            for line in bytes[start...end].split(separator: 10) {
                try Task.checkCancellation()
                parser.accept(Data(line), provider: ref.id.provider, sessionID: ref.id.sessionID)
            }
            offset += UInt64(end - bytes.startIndex + 1)
        } else if start > bytes.startIndex {
            offset += UInt64(start - bytes.startIndex)
        } else if bytes.count == 512 * 1024 {
            // Skip a single oversized log record instead of retaining an unbounded partial line.
            offset += UInt64(bytes.count)
            skippingLine = true
            limited = true
        }
        return AgentTaskSnapshot(items: parser.items, limited: limited || offset < size)
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    static func codexRollout(_ database: URL, ref: ExternalConversationReference) throws -> URL? {
        try ExternalSessionDatabase.withReadOnly(database) { db in
            var stmt: OpaquePointer?
            let sql = "SELECT substr(rollout_path,1,4097) FROM threads WHERE id=? AND cwd=? LIMIT 2"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, ref.id.sessionID, -1, transient)
            sqlite3_bind_text(stmt, 2, ref.directory, -1, transient)
            guard sqlite3_step(stmt) == SQLITE_ROW, let pointer = sqlite3_column_text(stmt, 0) else { return nil }
            let path = String(decoding: UnsafeBufferPointer(start: pointer, count: Int(sqlite3_column_bytes(stmt, 0))), as: UTF8.self)
            guard sqlite3_step(stmt) == SQLITE_DONE, !path.isEmpty, path.utf8.count <= 4096,
                  !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            let root = URL(fileURLWithPath: ref.storageRoot)
            let candidate = path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
            let canonical = ExternalSessionRoots.canonical(candidate)
            guard candidate.path == canonical.path, canonical.pathExtension == "jsonl",
                  ["sessions", "archived_sessions"].contains(where: { canonical.path.hasPrefix(root.appendingPathComponent($0).path + "/") }) else { return nil }
            return canonical
        }
    }

    static func openCodeTasks(_ database: URL, ref: ExternalConversationReference, queryCount: ((Int) -> Void)? = nil) throws -> AgentTaskSnapshot? {
        try ExternalSessionDatabase.withReadOnly(database, queryCount: queryCount) { db in
            var stmt: OpaquePointer?
            let sql = """
                SELECT substr(t.content,1,300), substr(t.status,1,32) FROM session s
                LEFT JOIN todo t ON t.session_id=s.id
                WHERE s.id=? AND s.directory=? ORDER BY t.position LIMIT 101
                """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, ref.id.sessionID, -1, transient)
            sqlite3_bind_text(stmt, 2, ref.directory, -1, transient)
            var items: [AgentTaskItem] = []
            var count = 0
            while true {
                try Task.checkCancellation()
                let step = sqlite3_step(stmt)
                if step == SQLITE_DONE { return count == 0 ? nil : AgentTaskSnapshot(items: items, limited: false) }
                guard step == SQLITE_ROW else { throw ExternalSessionDatabase.Failure.read }
                count += 1
                if count > 100 { return AgentTaskSnapshot(items: items, limited: true) }
                if let text = sqlite3_column_text(stmt, 0), let status = sqlite3_column_text(stmt, 1),
                   let item = AgentTaskItem(text: String(cString: text), status: String(cString: status)) { items.append(item) }
            }
        }
    }
}
