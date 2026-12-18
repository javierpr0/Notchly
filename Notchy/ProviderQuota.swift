import Foundation
import CoreFoundation
import Darwin

nonisolated struct QuotaWindow: Equatable, Sendable {
    let usedPercent: Double
    let minutes: Int
    let resetsAt: Date?
    let scope: String?
}

nonisolated struct QuotaReading: Equatable, Sendable {
    let provider: AgentProvider
    let windows: [QuotaWindow]
    let observedAt: Date
}

nonisolated enum QuotaFailure: Error, Equatable, Sendable {
    case unavailable, authentication, network, invalidResponse, rateLimited(Date?)
}

nonisolated enum ProviderQuotaParser {
    static func number(_ raw: Any?) -> Double? {
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite else { return nil }
        return value.doubleValue
    }

    static func date(_ raw: Any?) -> Date? {
        if let seconds = number(raw), seconds > 0, seconds < 100_000_000_000 {
            return Date(timeIntervalSince1970: seconds)
        }
        if let string = raw as? String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.date(from: string) ?? ISO8601DateFormatter().date(from: string)
        }
        return nil
    }

    static func parse(_ data: Data, provider: AgentProvider, now: Date = Date()) -> QuotaReading? {
        guard data.count <= 256 * 1024, let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var windows: [QuotaWindow] = []
        var observed = now
        func append(_ raw: Any?, percentKey: String, resetKey: String, minutes: Int, scope: String? = nil) {
            guard let row = raw as? [String: Any], let percent = number(row[percentKey]),
                  minutes > 0, minutes <= 525_600 else { return }
            windows.append(QuotaWindow(usedPercent: min(100, max(0, percent)), minutes: minutes,
                                       resetsAt: date(row[resetKey]), scope: scope))
        }
        switch provider {
        case .claude:
            // Documented Claude Code statusline payload. Never read OAuth credentials.
            guard let rates = root["rate_limits"] as? [String: Any] else { return nil }
            if let stamp = date(root["observedAt"]) { observed = stamp }
            append(rates["five_hour"], percentKey: "used_percentage", resetKey: "resets_at", minutes: 300)
            append(rates["seven_day"], percentKey: "used_percentage", resetKey: "resets_at", minutes: 10_080)
        case .openCode:
            guard let usage = root["usage"] as? [String: Any] else { return nil }
            append(usage["rolling"], percentKey: "percent", resetKey: "resetsAt", minutes: 300)
            append(usage["weekly"], percentKey: "percent", resetKey: "resetsAt", minutes: 10_080)
            append(usage["monthly"], percentKey: "percent", resetKey: "resetsAt", minutes: 43_200)
        case .codex:
            let buckets = root["rateLimitsByLimitId"] as? [String: [String: Any]]
            let fallback = root["rateLimits"] as? [String: Any]
            var selected = buckets ?? [:]
            if selected["codex"] == nil, let fallback { selected["codex"] = fallback }
            for key in selected.keys.sorted().prefix(20) {
                guard let bucket = selected[key] else { continue }
                let scope = key == "codex" ? nil : ShellSafety.sanitizeForDisplay(String((bucket["limitName"] as? String ?? key).prefix(64)))
                for (slot, defaultMinutes) in [("primary", 300), ("secondary", 10_080)] {
                    guard let row = bucket[slot] as? [String: Any] else { continue }
                    let duration = number(row["windowDurationMins"]) ?? Double(defaultMinutes)
                    guard duration >= 1, duration <= 525_600 else { continue }
                    append(row, percentKey: "usedPercent", resetKey: "resetsAt", minutes: Int(duration.rounded()), scope: scope)
                }
            }
        default: return nil
        }
        guard !windows.isEmpty, observed <= now.addingTimeInterval(60) else { return nil }
        return QuotaReading(provider: provider, windows: windows.sorted { $0.minutes < $1.minutes }, observedAt: observed)
    }

    static func claudeVisible(_ text: String, now: Date = Date()) -> QuotaReading? {
        // Read only the documented statusline example or explicit /usage headings.
        let rows = text.components(separatedBy: "\n").suffix(40)
        var values: [Int: Double] = [:]
        let statusline = try? NSRegularExpression(pattern: #"(?i)\b(5h|7d):\s*([0-9]+(?:\.[0-9]+)?)%"#)
        for row in rows {
            if let statusline {
                for match in statusline.matches(in: row, range: NSRange(row.startIndex..., in: row)) {
                    guard let a = Range(match.range(at: 1), in: row), let b = Range(match.range(at: 2), in: row),
                          let number = Double(row[b]), (0...100).contains(number) else { continue }
                    values[row[a].lowercased() == "5h" ? 300 : 10_080] = number
                }
            }
        }
        let lines = Array(rows)
        let used = try? NSRegularExpression(pattern: #"(?i)\b([0-9]+(?:\.[0-9]+)?)%\s+used\b"#)
        for i in lines.indices {
            let lower = lines[i].lowercased()
            let minutes: Int
            if lower.contains("current session") { minutes = 300 }
            else if lower.contains("current week") && !lower.contains("sonnet") && !lower.contains("opus") { minutes = 10_080 }
            else { continue }
            for row in lines[i..<min(lines.count, i + 4)] {
                guard let used, let match = used.firstMatch(in: row, range: NSRange(row.startIndex..., in: row)),
                      let range = Range(match.range(at: 1), in: row), let value = Double(row[range]),
                      (0...100).contains(value) else { continue }
                values[minutes] = value
                break
            }
        }
        let windows = values.keys.sorted().compactMap { minutes in
            values[minutes].map { QuotaWindow(usedPercent: $0, minutes: minutes, resetsAt: nil, scope: nil) }
        }
        return windows.isEmpty ? nil : QuotaReading(provider: .claude, windows: windows, observedAt: now)
    }
}

nonisolated struct QuotaState: Sendable {
    var lastGood: QuotaReading?
    var failure: QuotaFailure?
    var nextAllowed: Date?
    var strikes = 0
    var loading = false

    func isStale(at date: Date) -> Bool {
        guard let lastGood else { return false }
        return failure != nil || date.timeIntervalSince(lastGood.observedAt) > 300 || lastGood.windows.contains { ($0.resetsAt ?? .distantFuture) <= date }
    }

    mutating func finish(_ result: Result<QuotaReading, QuotaFailure>, at now: Date) {
        loading = false
        switch result {
        case .success(let reading):
            lastGood = reading
            failure = nil
            strikes = 0
            nextAllowed = now.addingTimeInterval(120)
        case .failure(let reason):
            failure = reason
            if case .rateLimited(let retry) = reason {
                strikes = min(10, strikes + 1)
                let delay = min(3600, 300 * pow(2, Double(strikes - 1)))
                nextAllowed = max(retry ?? now, now.addingTimeInterval(delay))
            } else {
                strikes = 0
                nextAllowed = now.addingTimeInterval(reason == .unavailable ? 60 : 120)
            }
        }
    }
}

actor ProviderQuotaCache {
    private var entries: [AgentProvider: QuotaState] = [:]
    private var tokens: [AgentProvider: UUID] = [:]

    func snapshot() -> [AgentProvider: QuotaState] { entries }

    func disable(_ provider: AgentProvider) {
        tokens.removeValue(forKey: provider)
        // Retain only cooldown, so disabling/re-enabling is not a rate-limit bypass.
        if let old = entries[provider] {
            entries[provider] = QuotaState(nextAllowed: old.nextAllowed, strikes: old.strikes)
        }
    }

    func refresh(_ provider: AgentProvider, enabled: Bool, at now: Date = Date(),
                 loader: @Sendable () async -> Result<QuotaReading, QuotaFailure>) async -> QuotaState {
        var state = entries[provider] ?? QuotaState()
        guard enabled else { disable(provider); return entries[provider] ?? QuotaState() }
        guard !Task.isCancelled, tokens[provider] == nil, (state.nextAllowed ?? .distantPast) <= now else { return state }
        let token = UUID()
        tokens[provider] = token
        state.loading = true
        state.nextAllowed = now.addingTimeInterval(120)
        entries[provider] = state
        let result = await loader()
        guard tokens[provider] == token else { return entries[provider] ?? QuotaState() }
        tokens.removeValue(forKey: provider)
        state.loading = false
        if !Task.isCancelled { state.finish(result, at: now) }
        entries[provider] = state
        return state
    }
}

private final class QuotaHTTPDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                               newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

nonisolated enum ProviderQuotaLoader {
    static let supported: [AgentProvider] = [.claude, .codex, .openCode]
    static let openCodeEndpoint = URL(string: "https://opencode.ai/inference/go/v1/usage")!

    static func load(_ provider: AgentProvider, home: URL, environment: [String: String],
                     claudeScreen: String? = nil) async -> Result<QuotaReading, QuotaFailure> {
        switch provider {
        case .claude:
            let file = home.appendingPathComponent(".notchly/claude-quota.json")
            let visible = claudeScreen.flatMap { ProviderQuotaParser.claudeVisible($0) }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if let data = try? BoundedFileIO.read(at: file, maxBytes: 64 * 1024),
               let reading = ProviderQuotaParser.parse(data, provider: .claude, now: modified),
               reading.observedAt <= Date().addingTimeInterval(60),
               visible == nil || Date().timeIntervalSince(reading.observedAt) <= 300 { return .success(reading) }
            return visible.map(Result.success) ?? .failure(.unavailable)
        case .openCode:
            let root = ExternalSessionRoots(home: home, environment: environment).openCode
            let data = try? BoundedFileIO.read(at: root.appendingPathComponent("auth.json"), maxBytes: 1_000_000)
            guard let key = openCodeKey(data, fallback: environment["OPENCODE_API_KEY"]) else { return .failure(.unavailable) }
            return await fetchOpenCode(key: key)
        case .codex:
            let work = Task.detached(priority: .utility) { () -> Result<QuotaReading, QuotaFailure> in
                do {
                    try Task.checkCancellation()
                    let shell = environment["SHELL"] ?? "/bin/zsh"
                    let login = try AgentLaunchEnvironment.resolve(shell: shell, directory: home.path, loginEnvironment: environment)
                    let executable = try login.executable(named: "codex")
                    guard !AgentProcessProbe.isShell(executable) else { return .failure(.unavailable) }
                    try Task.checkCancellation()
                    return try CodexQuotaProbe.read(executable: executable, directory: home, environment: login.variables)
                } catch { return .failure(.unavailable) }
            }
            return await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
        default: return .failure(.unavailable)
        }
    }

    static func openCodeKey(_ data: Data?, fallback: String?) -> String? {
        let root = data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        let entry = root?["opencode-go"] as? [String: Any]
        let configured = entry?["type"] as? String == "api" ? entry?["key"] as? String : nil
        for raw in [configured, fallback] {
            guard let raw else { continue }
            let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty, key.utf8.count <= 8192, !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) { return key }
        }
        return nil
    }

    static func request(key: String) -> URLRequest {
        var request = URLRequest(url: openCodeEndpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func interpretHTTP(status: Int, data: Data, retryAfter: String?, now: Date = Date()) -> Result<QuotaReading, QuotaFailure> {
        if status == 429 {
            let seconds = retryAfter.flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
            let retry = seconds.map { now.addingTimeInterval(min($0, 604_800)) } ?? retryAfter.flatMap(formatter.date(from:))
            return .failure(.rateLimited(retry))
        }
        if status == 401 { return .failure(.authentication) }
        if status == 403 { return .failure(.unavailable) }
        guard status == 200 else { return .failure(.network) }
        return ProviderQuotaParser.parse(data, provider: .openCode, now: now).map(Result.success) ?? .failure(.invalidResponse)
    }

    private static func fetchOpenCode(key: String) async -> Result<QuotaReading, QuotaFailure> {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config, delegate: QuotaHTTPDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request(key: key))
            guard let http = response as? HTTPURLResponse else { return .failure(.network) }
            if http.statusCode != 200 { return interpretHTTP(status: http.statusCode, data: Data(), retryAfter: http.value(forHTTPHeaderField: "Retry-After")) }
            var data = Data()
            for try await byte in bytes {
                try Task.checkCancellation()
                guard data.count < 256 * 1024 else { return .failure(.invalidResponse) }
                data.append(byte)
            }
            return interpretHTTP(status: http.statusCode, data: data, retryAfter: nil)
        } catch { return .failure(.network) }
    }
}

nonisolated enum CodexQuotaProbe {
    static func read(executable: String, directory: URL, environment: [String: String], timeout: Double = 15) throws -> Result<QuotaReading, QuotaFailure> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-c", "approval_policy=never", "-s", "read-only", "-a", "never", "app-server"]
        process.currentDirectoryURL = directory
        process.environment = environment
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning {
                process.terminate()
                let deadline = Date().addingTimeInterval(0.25)
                while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
                if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            }
            process.waitUntilExit()
            try? output.fileHandleForReading.close()
        }
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        let fd = output.fileHandleForReading.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return .failure(.network) }
        func send(_ message: String) throws { try input.fileHandleForWriting.write(contentsOf: Data((message + "\n").utf8)) }
        try send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"quota-reader","version":"1.0"}}}"#)
        var pending = Data()
        var total = 0
        var initialized = false
        var deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 100)
            if ready < 0 { if errno == EINTR { continue }; return .failure(.network) }
            if ready == 0 { continue }
            var buffer = [UInt8](repeating: 0, count: 16_384)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 { if errno == EAGAIN || errno == EINTR { continue }; return .failure(.network) }
            if count == 0 { return .failure(.network) }
            total += count
            guard total <= 512 * 1024 else { return .failure(.invalidResponse) }
            pending.append(contentsOf: buffer.prefix(count))
            while let newline = pending.firstIndex(of: 10) {
                let line = Data(pending[..<newline])
                pending.removeSubrange(...newline)
                guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let id = message["id"] as? Int else { continue }
                if id == 1, !initialized {
                    guard message["error"] == nil else { return .failure(.network) }
                    initialized = true
                    deadline = ProcessInfo.processInfo.systemUptime + timeout
                    try send(#"{"jsonrpc":"2.0","method":"initialized","params":{}}"#)
                    try send(#"{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read","params":{}}"#)
                } else if id == 2, initialized {
                    if message["error"] != nil { return .failure(.authentication) }
                    guard let result = message["result"], let data = try? JSONSerialization.data(withJSONObject: result),
                          let reading = ProviderQuotaParser.parse(data, provider: .codex) else { return .failure(.invalidResponse) }
                    return .success(reading)
                }
            }
        }
        return .failure(.network)
    }
}

/// How worried a quota reading should look. Thresholds are inclusive lower
/// bounds so a window exactly at the limit already reads as critical.
enum QuotaSeverity: Equatable {
    case normal, warning, critical

    static func level(usedPercent: Double) -> QuotaSeverity {
        if usedPercent >= 90 { return .critical }
        if usedPercent >= 70 { return .warning }
        return .normal
    }
}
