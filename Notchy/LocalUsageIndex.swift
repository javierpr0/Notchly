import Foundation
import SQLite3
import Darwin

nonisolated struct UsageTokens: Equatable, Sendable {
    var input: Int64 = 0
    var output: Int64 = 0
    var cacheRead: Int64 = 0
    var cacheWrite: Int64 = 0
    var total: Int64 { input + output + cacheRead + cacheWrite }

    mutating func add(_ other: Self) {
        input += other.input
        output += other.output
        cacheRead += other.cacheRead
        cacheWrite += other.cacheWrite
    }

    func delta(from previous: Self) -> Self? {
        guard input >= previous.input, output >= previous.output,
              cacheRead >= previous.cacheRead, cacheWrite >= previous.cacheWrite else { return nil }
        return Self(input: input - previous.input, output: output - previous.output,
                    cacheRead: cacheRead - previous.cacheRead, cacheWrite: cacheWrite - previous.cacheWrite)
    }
}

nonisolated struct LocalUsageRecord: Sendable {
    let key: String
    let session: String
    var date: Date
    var tokens: UsageTokens
    var reported: Double?
    var estimated: Double?
}

nonisolated struct LocalUsageFile: Sendable {
    let session: String?
    let records: [LocalUsageRecord]
    let partial: Bool
}

nonisolated struct LocalUsageTotals: Equatable, Sendable {
    var tokens = UsageTokens()
    var reportedUSD: Double?
    var estimatedUSD: Double?
    var unpricedTokens: Int64 = 0

    mutating func add(_ record: LocalUsageRecord) {
        tokens.add(record.tokens)
        if let cost = record.reported { reportedUSD = (reportedUSD ?? 0) + cost }
        else if let cost = record.estimated { estimatedUSD = (estimatedUSD ?? 0) + cost }
        else { unpricedTokens += record.tokens.total }
    }
}

nonisolated struct LocalUsageProviderReport: Identifiable, Sendable {
    let provider: AgentProvider
    let totals: LocalUsageTotals
    let daily: [LocalUsageTotals]
    let sessions: Int
    let partial: Bool
    var id: AgentProvider { provider }
}

nonisolated struct LocalUsageReport: Sendable {
    let days: [Date]
    let providers: [LocalUsageProviderReport]
}

nonisolated enum LocalUsageParser {
    static func count(_ raw: Any?) -> Int64 {
        guard let value = ProviderQuotaParser.number(raw), value >= 0, value <= 1_000_000_000_000,
              value.rounded(.towardZero) == value else { return 0 }
        return Int64(value)
    }

    static func cost(_ raw: Any?) -> Double? {
        ProviderQuotaParser.number(raw).flatMap { (0...1_000_000).contains($0) ? $0 : nil }
    }

    private static func label(_ raw: Any?) -> String? {
        guard let value = raw as? String, !value.isEmpty, value.utf8.count <= 256,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return value
    }

    private static func codexTokens(_ usage: [String: Any]) -> UsageTokens {
        let input = count(usage["input_tokens"])
        let read = min(count(usage["cached_input_tokens"]), input)
        let write = min(count(usage["cache_write_input_tokens"]), input - read)
        return UsageTokens(input: input - read - write, output: count(usage["output_tokens"]), cacheRead: read, cacheWrite: write)
    }

    static func estimated(provider: AgentProvider, model: String, tokens: UsageTokens, longCache: Int64 = 0) -> Double? {
        // Reference standard short-context API rates, USD per million tokens,
        // reviewed 2026-12-05. Not a plan bill; unknown models remain unpriced.
        let rates: (Double, Double, Double, Double, Double)
        if provider == .claude {
            switch model {
            case "claude-fable-5-2": rates = (8, 40, 0.20, 10, 16)
            case "claude-opus-5-5": rates = (4, 20, 0.20, 5, 8)
            case "claude-sonnet-5-5": rates = (2, 10, 0.10, 2.5, 4)
            case "claude-opus-4-6", "claude-opus-4-5-20251101": rates = (5, 25, 0.5, 6.25, 10)
            case "claude-sonnet-4-6", "claude-sonnet-4-5-20250929": rates = (3, 15, 0.3, 3.75, 6)
            case "claude-haiku-4-5-20251001": rates = (1, 5, 0.1, 1.25, 2)
            default: return nil
            }
        } else if provider == .codex {
            switch model {
            case "gpt-6.2-astra": rates = (8, 40, 0.40, 10, 20)
            case "gpt-6.2-sol": rates = (2, 10, 0.10, 2.5, 5)
            case "gpt-6-astra": rates = (10, 50, 1, 12.5, 25)
            case "gpt-6-sol": rates = (2, 10, 0.2, 2.5, 5)
            case "gpt-6.1-sol": rates = (2, 10, 0.10, 2.5, 5)
            case "gpt-6.1-terra": rates = (1, 5, 0.05, 1.25, 2.5)
            case "gpt-5.5" where tokens.cacheWrite == 0: rates = (5, 30, 0.5, 0, 0)
            case "gpt-5.4" where tokens.cacheWrite == 0: rates = (2.5, 15, 0.25, 0, 0)
            default: return nil
            }
        } else { return nil }
        let long = min(max(0, longCache), tokens.cacheWrite)
        return (Double(tokens.input) * rates.0 + Double(tokens.output) * rates.1 +
                Double(tokens.cacheRead) * rates.2 + Double(tokens.cacheWrite - long) * rates.3 +
                Double(long) * rates.4) / 1_000_000
    }

    static func parse(_ data: Data, provider: AgentProvider, partial: Bool = false) throws -> LocalUsageFile {
        var records: [LocalUsageRecord] = []
        var session: String?
        var model = ""
        var firstParty = false
        var previous: UsageTokens?
        var limited = partial
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        func timestamp(_ raw: Any?) -> Date? {
            if let value = ProviderQuotaParser.number(raw), value >= 0, value < 100_000_000_000 {
                return Date(timeIntervalSince1970: value)
            }
            guard let string = raw as? String else { return nil }
            return iso.date(from: string) ?? plain.date(from: string)
        }
        for line in data.split(separator: 10) {
            try Task.checkCancellation()
            if records.count >= 20_000 { limited = true; break }
            guard line.count <= 2 * 1024 * 1024 else { limited = true; continue }
            guard let row = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { limited = true; continue }
            switch provider {
            case .claude:
                guard row["type"] as? String == "assistant", row["isSynthetic"] as? Bool != true,
                      let message = row["message"] as? [String: Any], let usage = message["usage"] as? [String: Any],
                      let id = label(message["id"]), let session = label(row["sessionId"]),
                      let date = timestamp(row["timestamp"]) else { continue }
                let tokens = UsageTokens(input: count(usage["input_tokens"]), output: count(usage["output_tokens"]),
                                         cacheRead: count(usage["cache_read_input_tokens"]), cacheWrite: count(usage["cache_creation_input_tokens"]))
                let reported = cost(row["costUSD"])
                if tokens.total == 0 && reported == nil { continue }
                let name = label(message["model"]) ?? ""
                let long = count((usage["cache_creation"] as? [String: Any])?["ephemeral_1h_input_tokens"])
                records.append(.init(key: id, session: session, date: date, tokens: tokens, reported: reported,
                                     estimated: reported == nil ? estimated(provider: provider, model: name, tokens: tokens, longCache: long) : nil))
            case .codex:
                guard let payload = row["payload"] as? [String: Any] else { continue }
                switch row["type"] as? String {
                case "session_meta":
                    if session == nil {
                        session = label(payload["id"])
                        firstParty = payload["model_provider"] as? String == "openai"
                    }
                case "turn_context": model = label(payload["model"]) ?? model
                case "event_msg":
                    guard let session, payload["type"] as? String == "token_count",
                          let info = payload["info"] as? [String: Any],
                          let totalRaw = info["total_token_usage"] as? [String: Any] else { continue }
                    let total = codexTokens(totalRaw)
                    let last = (info["last_token_usage"] as? [String: Any]).map(codexTokens)
                    let delta: UsageTokens?
                    if let previous { delta = total.delta(from: previous) ?? (last == total ? last : nil) }
                    else { delta = last }
                    previous = total
                    guard let delta else { limited = true; continue }
                    guard delta.total > 0, let date = timestamp(row["timestamp"]) else { continue }
                    records.append(.init(key: session + ":" + String(records.count), session: session, date: date, tokens: delta,
                                         reported: nil, estimated: firstParty ? estimated(provider: provider, model: model, tokens: delta) : nil))
                default: break
                }
            case .grok:
                guard row["method"] as? String == "_x.ai/session/update",
                      let parameters = row["params"] as? [String: Any], let update = parameters["update"] as? [String: Any],
                      update["sessionUpdate"] as? String == "turn_completed",
                      let session = label(parameters["sessionId"]), let prompt = label(update["prompt_id"]),
                      let date = timestamp(row["timestamp"]) else { continue }
                guard let usage = update["usage"] as? [String: Any] else { limited = true; continue }
                let input = count(usage["inputTokens"])
                let read = min(input, count(usage["cachedReadTokens"]))
                let write = min(input - read, count(usage["cacheCreationTokens"]))
                let tokens = UsageTokens(input: input - read - write, output: count(usage["outputTokens"]), cacheRead: read, cacheWrite: write)
                let incomplete = usage["usageIsIncomplete"] as? Bool == true
                let partialCost = usage["costIsPartial"] as? Bool == true
                limited = limited || incomplete
                let ticks = ProviderQuotaParser.number(usage["costUsdTicks"])
                let reported = !incomplete && !partialCost ? ticks.flatMap { $0 > 0 && $0 <= 1e16 ? $0 / 1e10 : nil } : nil
                if tokens.total > 0 || reported != nil {
                    records.append(.init(key: session + ":" + prompt, session: session, date: date, tokens: tokens, reported: reported, estimated: nil))
                }
            default: continue
            }
        }
        return LocalUsageFile(session: session, records: records, partial: limited)
    }

    static func aggregate(provider: AgentProvider, records: [LocalUsageRecord], days: [Date],
                          calendar: Calendar, partial: Bool) -> LocalUsageProviderReport {
        var unique: [String: LocalUsageRecord] = [:]
        for row in records {
            if let old = unique[row.key] {
                var selected = row.tokens.total >= old.tokens.total ? row : old
                selected.date = min(row.date, old.date)
                selected.reported = row.reported ?? old.reported
                unique[row.key] = selected
            } else { unique[row.key] = row }
        }
        var totals = LocalUsageTotals()
        var daily = Array(repeating: LocalUsageTotals(), count: days.count)
        var sessions: Set<String> = []
        let positions = Dictionary(uniqueKeysWithValues: days.enumerated().map { ($0.element, $0.offset) })
        for record in unique.values {
            guard let index = positions[calendar.startOfDay(for: record.date)] else { continue }
            totals.add(record)
            daily[index].add(record)
            sessions.insert(record.session)
        }
        return LocalUsageProviderReport(provider: provider, totals: totals, daily: daily, sessions: sessions.count, partial: partial)
    }
}

actor LocalUsageIndex {
    private struct FileCache {
        let size: Int
        let modified: Date
        let inode: UInt64
        let value: LocalUsageFile
    }
    private var cache: [URL: FileCache] = [:]

    func clear() { cache.removeAll() }

    func refresh(home: URL, environment: [String: String], days count: Int,
                 now: Date = Date(), calendar: Calendar = .current) throws -> LocalUsageReport {
        let count = min(max(1, count), 30)
        let today = calendar.startOfDay(for: now)
        let days = (0..<count).compactMap { calendar.date(byAdding: .day, value: $0 - count + 1, to: today) }
        guard let since = days.first else { return LocalUsageReport(days: [], providers: []) }
        let roots = ExternalSessionRoots(home: home, environment: environment)
        let grok = ExternalSessionRoots.canonical(environment["GROK_HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil } ?? home.appendingPathComponent(".grok"))
        var reports: [LocalUsageProviderReport] = []
        var next: [URL: FileCache] = [:]
        for provider in [AgentProvider.claude, .codex, .openCode, .grok] {
            try Task.checkCancellation()
            if provider == .openCode {
                let path = roots.openCode.appendingPathComponent("opencode.db")
                var info = stat()
                let exists = lstat(path.path, &info) == 0
                let result: LocalUsageFile
                if exists {
                    result = (try? Self.openCode(path, since: since, until: now)) ?? LocalUsageFile(session: nil, records: [], partial: true)
                } else { result = LocalUsageFile(session: nil, records: [], partial: errno != ENOENT) }
                reports.append(LocalUsageParser.aggregate(provider: provider, records: result.records, days: days, calendar: calendar, partial: result.partial))
                continue
            }

            var partial = false
            let directories: [(URL, Int)]
            if provider == .claude { directories = [(roots.claude.appendingPathComponent("projects"), 4)] }
            else if provider == .codex { directories = [(roots.codex.appendingPathComponent("sessions"), 5), (roots.codex.appendingPathComponent("archived_sessions"), 5)] }
            else { directories = [(grok.appendingPathComponent("sessions"), 2), (grok.appendingPathComponent("archived_sessions"), 2)] }
            var candidates: [(URL, Date)] = []
            for (directory, depth) in directories {
                candidates += files(directory, depth: depth, since: since, provider: provider, partial: &partial)
            }
            candidates.sort { $0.1 > $1.1 }
            if candidates.count > 2_500 { partial = true }
            var remaining = 64 * 1024 * 1024
            var records: [LocalUsageRecord] = []
            var retainedCount = 0
            var seenSessions: Set<String> = []
            for (url, modified) in candidates.prefix(2_500) {
                try Task.checkCancellation()
                var statInfo = stat()
                guard url.path == ExternalSessionRoots.canonical(url).path,
                      lstat(url.path, &statInfo) == 0, statInfo.st_mode & S_IFMT == S_IFREG,
                      let size = Int(exactly: statInfo.st_size), size >= 0 else { partial = true; continue }
                let inode = UInt64(statInfo.st_ino)
                let cached: FileCache
                if let saved = cache[url], saved.size == size, saved.modified == modified, saved.inode == inode {
                    cached = saved
                } else {
                    let maxBytes = 16 * 1024 * 1024
                    if provider == .codex && size > maxBytes { partial = true; continue }
                    let readSize = min(size, maxBytes)
                    guard readSize <= remaining else { partial = true; break }
                    remaining -= readSize
                    do {
                        let data = try BoundedFileIO.read(at: url, maxBytes: maxBytes, tail: provider != .codex,
                                                          discardLeadingLine: true, checkCancellation: { try Task.checkCancellation() })
                        let parsed = try LocalUsageParser.parse(data, provider: provider, partial: size > maxBytes)
                        cached = FileCache(size: size, modified: modified, inode: inode, value: parsed)
                    } catch is CancellationError { throw CancellationError() }
                    catch { partial = true; continue }
                }
                partial = partial || cached.value.partial
                if provider == .codex, let session = cached.value.session, !seenSessions.insert(session).inserted { continue }
                guard retainedCount + cached.value.records.count <= 20_000 else { partial = true; break }
                retainedCount += cached.value.records.count
                next[url] = cached
                records += cached.value.records.filter { $0.date >= since && $0.date <= now }
            }
            reports.append(LocalUsageParser.aggregate(provider: provider, records: records, days: days, calendar: calendar, partial: partial))
        }
        try Task.checkCancellation()
        cache = next
        return LocalUsageReport(days: days, providers: reports)
    }

    private func files(_ root: URL, depth: Int, since: Date, provider: AgentProvider, partial: inout Bool) -> [(URL, Date)] {
        var info = stat()
        guard lstat(root.path, &info) == 0 else { if errno != ENOENT { partial = true }; return [] }
        guard info.st_mode & S_IFMT == S_IFDIR, root.path == ExternalSessionRoots.canonical(root).path else { partial = true; return [] }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        var failed = false
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in failed = true; return true }) else { partial = true; return [] }
        var result: [(URL, Date)] = []
        var visited = 0
        for case let url as URL in enumerator {
            if Task.isCancelled { break }
            visited += 1
            if visited > 50_000 { partial = true; break }
            guard let item = try? url.resourceValues(forKeys: Set(keys)) else { partial = true; continue }
            if item.isSymbolicLink == true { enumerator.skipDescendants(); continue }
            if item.isDirectory == true {
                if enumerator.level >= depth { enumerator.skipDescendants() }
            } else if item.isRegularFile == true, url.pathExtension == "jsonl",
                      provider != .grok || url.lastPathComponent == "updates.jsonl",
                      let modified = item.contentModificationDate, modified >= since {
                result.append((url, modified))
            }
        }
        partial = partial || failed
        return result
    }

    static func openCode(_ url: URL, since: Date, until: Date, queryCount: ((Int) -> Void)? = nil) throws -> LocalUsageFile {
        try ExternalSessionDatabase.withReadOnly(url, queryCount: queryCount) { db in
            var records: [LocalUsageRecord] = []
            var seen: Set<String> = []
            var partial = false
            var tableStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT name FROM sqlite_schema WHERE type='table' AND name IN ('session_message','message')", -1, &tableStmt, nil) == SQLITE_OK,
                  let tableStmt else { throw ExternalSessionDatabase.Failure.schema }
            var tables: Set<String> = []
            while sqlite3_step(tableStmt) == SQLITE_ROW {
                if let name = sqlite3_column_text(tableStmt, 0) { tables.insert(String(cString: name)) }
            }
            sqlite3_finalize(tableStmt)
            let queries = [
                ("session_message", "SELECT id,session_id,time_created,json_extract(data,'$.tokens'),json_extract(data,'$.cost') FROM session_message WHERE time_created>=? AND time_created<=? AND type='assistant' AND json_valid(data) AND length(data)<=2097152 AND length(id)<=120 AND length(session_id)<=120 ORDER BY time_created DESC,id LIMIT 20001"),
                ("message", "SELECT id,session_id,time_created,json_extract(data,'$.tokens'),json_extract(data,'$.cost') FROM message WHERE time_created>=? AND time_created<=? AND json_valid(data) AND length(data)<=2097152 AND length(id)<=120 AND length(session_id)<=120 AND CASE WHEN json_valid(data) THEN json_extract(data,'$.role') END='assistant' ORDER BY time_created DESC,id LIMIT 20001"),
            ]
            for (table, query) in queries where tables.contains(table) {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK, let stmt else { partial = true; continue }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int64(stmt, 1, Int64(since.timeIntervalSince1970 * 1000))
                sqlite3_bind_int64(stmt, 2, Int64(until.timeIntervalSince1970 * 1000))
                var count = 0
                while true {
                    try Task.checkCancellation()
                    let step = sqlite3_step(stmt)
                    if step == SQLITE_DONE { break }
                    guard step == SQLITE_ROW else { partial = true; break }
                    count += 1
                    if count > 20_000 || records.count >= 20_000 { partial = true; break }
                    guard let idPtr = sqlite3_column_text(stmt, 0), let sessionPtr = sqlite3_column_text(stmt, 1) else { continue }
                    let id = String(cString: idPtr), session = String(cString: sessionPtr)
                    guard seen.insert(id).inserted else { continue }
                    let date = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2) / 1000)
                    let raw = sqlite3_column_text(stmt, 3).flatMap { ptr in
                        try? JSONSerialization.jsonObject(with: Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, 3)))) as? [String: Any]
                    } ?? [:]
                    let cache = raw["cache"] as? [String: Any]
                    let tokens = UsageTokens(input: LocalUsageParser.count(raw["input"]),
                                             output: LocalUsageParser.count(raw["output"]) + LocalUsageParser.count(raw["reasoning"]),
                                             cacheRead: LocalUsageParser.count(cache?["read"]), cacheWrite: LocalUsageParser.count(cache?["write"]))
                    let costType = sqlite3_column_type(stmt, 4)
                    let reported = [SQLITE_FLOAT, SQLITE_INTEGER].contains(costType) ? LocalUsageParser.cost(sqlite3_column_double(stmt, 4)) : nil
                    if tokens.total > 0 || reported != nil { records.append(.init(key: id, session: session, date: date, tokens: tokens, reported: reported, estimated: nil)) }
                }
            }
            return LocalUsageFile(session: nil, records: records, partial: partial || tables.isEmpty)
        }
    }
}
