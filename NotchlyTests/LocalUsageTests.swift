import XCTest
import SQLite3

@MainActor
final class LocalUsageTests: XCTestCase {
    func testClaudeDeduplicationAndSeparateReportedEstimatedCost() throws {
        let data = """
            {"type":"assistant","timestamp":"2025-01-01T12:00:00Z","sessionId":"s","message":{"id":"m","model":"claude-sonnet-5-5","usage":{"input_tokens":100,"output_tokens":2}}}
            {"type":"assistant","timestamp":"2025-01-01T12:00:02Z","sessionId":"s","costUSD":0.25,"message":{"id":"m","model":"claude-sonnet-5-5","usage":{"input_tokens":100,"output_tokens":5}}}
            {"type":"assistant","timestamp":"2025-01-01T12:00:03Z","sessionId":"s","message":{"id":"other","model":"unknown","usage":{"input_tokens":20,"output_tokens":1}}}
            """
        let file = try LocalUsageParser.parse(Data(data.utf8), provider: .claude)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let day = calendar.startOfDay(for: ISO8601DateFormatter().date(from: "2025-01-01T12:00:00Z")!)
        let report = LocalUsageParser.aggregate(provider: .claude, records: file.records, days: [day], calendar: calendar, partial: false)
        XCTAssertEqual(report.totals.tokens.total, 126)
        XCTAssertEqual(report.totals.reportedUSD, 0.25)
        XCTAssertNil(report.totals.estimatedUSD)
        XCTAssertEqual(report.totals.unpricedTokens, 21)
        XCTAssertEqual(report.sessions, 1)
        XCTAssertEqual(report.daily.first?.tokens.total, 126)
        XCTAssertNotNil(LocalUsageParser.estimated(provider: .claude, model: "claude-sonnet-5-5", tokens: .init(input: 1_000_000)))
    }

    func testCodexCumulativeDeltasAndCacheAreNotDoubleCounted() throws {
        let data = """
            {"type":"session_meta","payload":{"id":"s","model_provider":"openai"}}
            {"type":"turn_context","payload":{"model":"gpt-6.2-sol"}}
            {"type":"event_msg","timestamp":"2025-01-01T12:00:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":20,"output_tokens":5},"last_token_usage":{"input_tokens":100,"cached_input_tokens":20,"output_tokens":5}}}}
            {"type":"event_msg","timestamp":"2025-01-02T12:00:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":200,"cached_input_tokens":40,"output_tokens":10},"last_token_usage":{"input_tokens":100,"cached_input_tokens":20,"output_tokens":5}}}}
            {"type":"event_msg","timestamp":"2025-01-02T12:00:01Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":200,"cached_input_tokens":40,"output_tokens":10}}}}
            """
        let parsed = try LocalUsageParser.parse(Data(data.utf8), provider: .codex)
        XCTAssertEqual(parsed.records.count, 2)
        XCTAssertEqual(parsed.records.map(\.tokens.total), [105, 105])
        XCTAssertEqual(parsed.records.first?.tokens.input, 80)
        XCTAssertEqual(parsed.records.first?.tokens.cacheRead, 20)
        XCTAssertNotNil(parsed.records.first?.estimated)
    }

    func testGrokIncompleteCostRemainsUnpriced() throws {
        let data = """
            {"method":"_x.ai/session/update","timestamp":1000,"params":{"sessionId":"s","update":{"sessionUpdate":"turn_completed","prompt_id":"p","usage":{"inputTokens":20,"cachedReadTokens":5,"outputTokens":3,"costUsdTicks":5000000000,"costIsPartial":true}}}}
            """
        let record = try XCTUnwrap(LocalUsageParser.parse(Data(data.utf8), provider: .grok).records.first)
        XCTAssertEqual(record.tokens.total, 23)
        XCTAssertNil(record.reported)
        XCTAssertNil(record.estimated)
    }

    func testOpenCodeBothSchemasAreReadOnceAndReadonly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = ExternalSessionRoots.canonical(root).appendingPathComponent("opencode.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE session_message(id TEXT,session_id TEXT,time_created INTEGER,type TEXT,data TEXT);
            CREATE TABLE message(id TEXT,session_id TEXT,time_created INTEGER,data TEXT);
            INSERT INTO session_message VALUES('same','s',1000,'assistant','{"tokens":{"input":6,"output":4,"cache":{"read":5}},"cost":0.25}');
            INSERT INTO message VALUES('same','s',1000,'{"role":"assistant","tokens":{"input":10},"cost":1}');
            INSERT INTO message VALUES('other','s',1000,'{"role":"assistant","tokens":{"input":5,"output":2,"reasoning":3},"cost":0.5}');
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let original = try Data(contentsOf: file)
        let result = try LocalUsageIndex.openCode(file, since: Date(timeIntervalSince1970: 0), until: Date(timeIntervalSince1970: 2))
        XCTAssertEqual(result.records.count, 2)
        XCTAssertEqual(result.records.map(\.tokens.total).sorted(), [10, 15])
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testSQLiteStatementCountDoesNotGrowWithRows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = ExternalSessionRoots.canonical(root).appendingPathComponent("opencode.db")
        func write(_ sql: String) throws {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        try write("""
            CREATE TABLE session(id TEXT,directory TEXT,title TEXT,time_updated INTEGER);
            CREATE TABLE todo(session_id TEXT,content TEXT,status TEXT,position INTEGER);
            CREATE TABLE message(id TEXT,session_id TEXT,time_created INTEGER,data TEXT);
            INSERT INTO session VALUES('own','/project','Title',1000);
            """)
        let ref = ExternalConversationReference(id: .init(provider: .openCode, sessionID: "own"), directory: "/project", storageRoot: root.path)
        func counts() throws -> [Int] {
            var result = [Int](repeating: 0, count: 3)
            _ = try ExternalSessionDatabase.read(file, provider: .openCode, limit: 1000, queryCount: { result[0] = $0 })
            _ = try AgentProgressReader.openCodeTasks(file, ref: ref, queryCount: { result[1] = $0 })
            _ = try LocalUsageIndex.openCode(file, since: Date(timeIntervalSince1970: 0), until: Date(timeIntervalSince1970: 2), queryCount: { result[2] = $0 })
            return result
        }
        let first = try counts()
        try write((1...100).map { i in """
            INSERT INTO session VALUES('s\(i)','/project','Title',1000);
            INSERT INTO todo VALUES('own','Task','pending',\(i));
            INSERT INTO message VALUES('m\(i)','s\(i)',1000,'{"role":"assistant","tokens":{"input":1}}');
            """ }.joined(separator: "\n"))
        let expanded = try counts()
        XCTAssertEqual(first, expanded)
        XCTAssertTrue(first.allSatisfy { $0 > 0 && $0 <= 6 })
    }

    func testIndexReadsSyntheticRootsAndClears() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent(".claude/projects/project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let row: [String: Any] = ["type": "assistant", "timestamp": timestamp, "sessionId": "s",
                                  "message": ["id": "m", "model": "unknown", "usage": ["input_tokens": 10]]]
        try JSONSerialization.data(withJSONObject: row).write(to: root.appendingPathComponent("fixture.jsonl"))
        let index = LocalUsageIndex()
        let report = try await index.refresh(home: home, environment: [:], days: 7)
        XCTAssertEqual(report.providers.first(where: { $0.provider == .claude })?.totals.tokens.total, 10)
        await index.clear()
        try FileManager.default.removeItem(at: root.appendingPathComponent("fixture.jsonl"))
        let again = try await index.refresh(home: home, environment: [:], days: 7)
        XCTAssertEqual(again.providers.first(where: { $0.provider == .claude })?.totals.tokens.total, 0)
    }
}
