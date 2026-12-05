import XCTest
import SQLite3

@MainActor
final class AgentTaskProgressTests: XCTestCase {
    func testClaudeSnapshotAndTasksRespectExactSessionAndSidechain() {
        var parser = AgentTaskParser()
        func feed(_ text: String) { parser.accept(Data(text.utf8), provider: .claude, sessionID: "own") }
        feed(#"{"type":"assistant","sessionId":"own","message":{"content":[{"type":"tool_use","name":"TodoWrite","input":{"todos":[{"content":"First","status":"in_progress"}]}}]}}"#)
        XCTAssertEqual(parser.items.first?.text, "First")
        feed(#"{"type":"assistant","sessionId":"other","message":{"content":[{"type":"tool_use","name":"TodoWrite","input":{"todos":[{"content":"Wrong","status":"pending"}]}}]}}"#)
        feed(#"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"tool_use","name":"TodoWrite","input":{"todos":[{"content":"Subagent","status":"pending"}]}}]}}"#)
        XCTAssertEqual(parser.items.first?.text, "First")
        feed(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tool_1","name":"TaskCreate","input":{"subject":"New task"}}]}}"#)
        feed(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tool_1","content":"Task #3 created successfully: New task"}]}}"#)
        XCTAssertEqual(parser.items.first?.text, "New task")
        feed(#"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"3","status":"completed"}}]}}"#)
        XCTAssertEqual(parser.items.first?.status, .completed)
    }

    func testCodexExactFileIsReadIncrementallyAndNeverUsesNeighborSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let canonical = ExternalSessionRoots.canonical(root)
        let file = canonical.appendingPathComponent("sessions/own.jsonl")
        let initial = #"{"type":"session_meta","payload":{"id":"own","cwd":"/project"}}"# + "\n" +
            #"{"payload":{"type":"function_call","name":"update_plan","arguments":{"plan":[{"step":"first","status":"pending"}]}}}"# + "\n"
        try Data(initial.utf8).write(to: file)
        try Data((#"{"type":"session_meta","payload":{"id":"other","cwd":"/project"}}"# + "\n" +
            #"{"payload":{"type":"function_call","name":"update_plan","arguments":{"plan":[{"step":"other","status":"completed"}]}}}"# + "\n").utf8)
            .write(to: canonical.appendingPathComponent("sessions/neighbor.jsonl"))
        let ref = ExternalConversationReference(id: .init(provider: .codex, sessionID: "own"), directory: "/project", storageRoot: canonical.path)
        let reader = AgentProgressReader()
        let first = try await reader.read(ref)
        XCTAssertEqual(first?.items.first?.text, "first")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((#"{"payload":{"type":"function_call","name":"update_plan","arguments":{"plan":[{"step":"second","status":"completed"}]}}}"# + "\n").utf8))
        try handle.close()
        let next = try await reader.read(ref)
        XCTAssertEqual(next?.items.first?.text, "second")
        XCTAssertEqual(next?.items.first?.status, .completed)
        let unknown = ExternalConversationReference(id: .init(provider: .codex, sessionID: "missing"), directory: "/project", storageRoot: canonical.path)
        let missing = try await reader.read(unknown)
        XCTAssertNil(missing)
    }

    func testOpenCodeQueryIsReadOnlyAndExact() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("opencode"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let canonical = ExternalSessionRoots.canonical(root)
        let file = canonical.appendingPathComponent("opencode/opencode.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE session(id TEXT,directory TEXT,title TEXT,time_updated INTEGER);
            CREATE TABLE todo(session_id TEXT,content TEXT,status TEXT,position INTEGER);
            INSERT INTO session VALUES('own','/project','Title',1000),('other','/project','Other',2000);
            INSERT INTO todo VALUES('own','Correct','pending',0),('other','Wrong','completed',0);
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let original = try Data(contentsOf: file)
        let ref = ExternalConversationReference(id: .init(provider: .openCode, sessionID: "own"), directory: "/project", storageRoot: canonical.path)
        let reader = AgentProgressReader()
        let result = try await reader.read(ref)
        XCTAssertEqual(result?.items.first?.text, "Correct")
        XCTAssertEqual(result?.items.count, 1)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }
}
