import Foundation
import XCTest
import SQLite3

@MainActor
final class ExternalSessionIndexTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func database(_ url: URL, statements: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_exec(database, statements, nil, nil, nil), SQLITE_OK)
    }

    func testFourProvidersAndReadOnlyDatabase() async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let roots = ExternalSessionRoots(home: home)
        try write("""
            {"type":"user","sessionId":"claude-1","cwd":"/project/one","message":{"content":"Claude title"}}
            """, to: roots.claude.appendingPathComponent("projects/one/claude.jsonl"))
        let codex = roots.codex.appendingPathComponent("state_5.sqlite")
        try database(codex, statements: """
            CREATE TABLE threads(id TEXT,cwd TEXT,title TEXT,updated_at INTEGER,updated_at_ms INTEGER,archived INTEGER);
            INSERT INTO threads VALUES('codex-1','/project/two','Codex title',12,12001,0);
            """)
        let original = try Data(contentsOf: codex)
        try database(roots.openCode.appendingPathComponent("opencode.db"), statements: """
            CREATE TABLE session(id TEXT,directory TEXT,title TEXT,time_updated INTEGER,time_archived INTEGER);
            INSERT INTO session VALUES('open-1','/project/one','OpenCode title',15000,1);
            """)
        try database(roots.hermes.appendingPathComponent("state.db"), statements: """
            CREATE TABLE sessions(id TEXT,cwd TEXT,title TEXT,started_at REAL,last_activity_at REAL,ended_at REAL,source TEXT,hidden INTEGER,archived INTEGER,parent_session_id TEXT,end_reason TEXT);
            CREATE TABLE messages(id INTEGER,session_id TEXT,role TEXT,content TEXT);
            CREATE INDEX session_message ON messages(session_id,id);
            INSERT INTO sessions VALUES('hermes-1','/project/three','',10,20,NULL,'cli',0,0,NULL,NULL);
            INSERT INTO sessions VALUES('hidden','/project/three','Hidden',10,21,NULL,'cli',1,0,NULL,NULL);
            INSERT INTO sessions VALUES('subagent','/project/three','Internal',10,22,NULL,'subagent',0,0,NULL,NULL);
            INSERT INTO messages VALUES(1,'hermes-1','user','Hermes prompt');
            """)
        for (url, provider) in [(roots.openCode.appendingPathComponent("opencode.db"), AgentProvider.openCode),
                                (roots.hermes.appendingPathComponent("state.db"), AgentProvider.hermes)] {
            do { let rows = try ExternalSessionDatabase.read(url, provider: provider, limit: 10); XCTAssertEqual(rows.0.count, 1) }
            catch { XCTFail("database read: \(error); \(url.path); canonical: \(url.resolvingSymlinksInPath().path)") }
        }
        let index = ExternalSessionIndex()
        try await index.refresh(roots: roots)
        let result = await index.page()
        XCTAssertEqual(result.total, 4)
        XCTAssertEqual(Set(result.sessions.map(\.id.provider)), Set([.claude, .codex, .openCode, .hermes]))
        XCTAssertEqual(result.sessions.first(where: { $0.id.provider == .hermes })?.title, "Hermes prompt")
        XCTAssertEqual(result.sessions.first(where: { $0.id.provider == .openCode })?.archived, true)
        XCTAssertEqual(try XCTUnwrap(result.sessions.first(where: { $0.id.provider == .codex })?.updatedAt.timeIntervalSince1970), 12.001, accuracy: 0.00001)
        XCTAssertEqual(original, try Data(contentsOf: codex))
        XCTAssertTrue(result.unavailableProviders.isEmpty)
    }

    func testHermesAndCodexGroupedReadsKeepConstantStatements() throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let roots = ExternalSessionRoots(home: home)
        let hermes = roots.hermes.appendingPathComponent("state.db")
        let codex = roots.codex.appendingPathComponent("state_5.sqlite")
        try database(hermes, statements: """
            CREATE TABLE sessions(id TEXT PRIMARY KEY,cwd TEXT,title TEXT,started_at REAL,last_activity_at REAL,ended_at REAL,source TEXT,hidden INTEGER,archived INTEGER,parent_session_id TEXT,end_reason TEXT);
            CREATE TABLE messages(id INTEGER PRIMARY KEY,session_id TEXT,role TEXT,content TEXT);
            CREATE INDEX session_message ON messages(session_id,id);
            INSERT INTO sessions VALUES('own','/project','',1,2,NULL,'cli',0,0,NULL,NULL);
            INSERT INTO messages VALUES(1,'own','assistant','not a title');
            INSERT INTO messages VALUES(2,'own','user','First message');
            INSERT INTO messages VALUES(3,'own','user','Later message');
            """)
        try database(codex, statements: """
            CREATE TABLE threads(id TEXT,cwd TEXT,title TEXT,updated_at INTEGER,archived INTEGER);
            INSERT INTO threads VALUES('own','/project','Codex title',1,0);
            """)
        func read(_ path: URL, provider: AgentProvider) throws -> ([ExternalSessionMetadata], Int) {
            var statements = 0
            let result = try ExternalSessionDatabase.read(path, provider: provider, limit: 110, queryCount: { statements = $0 })
            return (result.0, statements)
        }
        let original = try read(hermes, provider: .hermes)
        let originalCodex = try read(codex, provider: .codex)
        XCTAssertEqual(original.0.first?.title, "First message")
        try database(hermes, statements: (1...100).map { i in
            "INSERT INTO sessions VALUES('s\(i)','/project','',1,3,NULL,'cli',0,0,NULL,NULL); INSERT INTO messages VALUES(\(i+3),'s\(i)','user','Fixture \(i)');"
        }.joined(separator: "\n"))
        try database(codex, statements: (1...100).map { i in
            "INSERT INTO threads VALUES('s\(i)','/project','Fixture \(i)',1,0);"
        }.joined(separator: "\n"))
        let expanded = try read(hermes, provider: .hermes)
        let expandedCodex = try read(codex, provider: .codex)
        XCTAssertEqual(expanded.0.count, 101)
        XCTAssertEqual(expandedCodex.0.count, 101)
        XCTAssertEqual(original.1, expanded.1)
        XCTAssertEqual(originalCodex.1, expandedCodex.1)
        XCTAssertTrue((1...6).contains(expanded.1))
        XCTAssertTrue((1...6).contains(expandedCodex.1))
        XCTAssertEqual(expanded.0.first { $0.id.sessionID == "own" }?.title, "First message")
    }

    func testFallbackFilesCacheFiltersPaginationAndClear() async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let roots = ExternalSessionRoots(home: home, environment: ["CODEX_HOME": home.appendingPathComponent("custom").path])
        let codex = roots.codex.appendingPathComponent("archived_sessions/rollout.jsonl")
        try write("""
            {"type":"session_meta","payload":{"id":"abc_123","cwd":"/project","timestamp":"2025-01-01T00:00:00Z"}}
            {"type":"response_item","payload":{"role":"user","content":[{"text":"Fix login"}]}}
            """, to: codex)
        let open = roots.openCode.appendingPathComponent("storage/session/project/session.json")
        try write(#"{"id":"ses_2","directory":"/project","title":"OpenCode progress","time":{"updated":1000}}"#, to: open)
        let index = ExternalSessionIndex()
        try await index.refresh(roots: roots)
        let first = await index.page(project: "/project", limit: 1)
        XCTAssertEqual(first.total, 2)
        XCTAssertEqual(first.nextOffset, 1)
        let second = await index.page(offset: 1, limit: 1)
        XCTAssertNil(second.nextOffset)
        let matches = await index.page(provider: .codex, query: "FIX LOGIN")
        XCTAssertEqual(matches.sessions.first?.id.sessionID, "abc_123")
        XCTAssertEqual(matches.sessions.first?.archived, true)
        let initialCount = await index.parsedSources
        XCTAssertEqual(initialCount, 2)
        try await index.refresh(roots: roots)
        let cached = await index.parsedSources
        XCTAssertEqual(cached, 0)
        try write(#"{"id":"ses_2","directory":"/project","title":"Changed","time":{"updated":2000}}"#, to: open)
        try await index.refresh(roots: roots)
        let parsed = await index.parsedSources
        XCTAssertEqual(parsed, 1)
        let changed = await index.page(query: "Changed")
        XCTAssertEqual(changed.total, 1)
        try FileManager.default.removeItem(at: codex)
        try await index.refresh(roots: roots)
        let afterDelete = await index.page()
        XCTAssertEqual(afterDelete.total, 1)
        await index.clear()
        let cleared = await index.page()
        XCTAssertEqual(cleared.total, 0)
    }

    func testRejectsMalformedIDsPathsSymlinksAndOversizedMetadata() async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let roots = ExternalSessionRoots(home: home)
        let data = roots.openCode.appendingPathComponent("storage/session/project")
        try write(#"{"id":"--flag","directory":"/project","title":"Bad"}"#, to: data.appendingPathComponent("bad.json"))
        try write(#"{"id":"valid","directory":"relative","title":"Bad"}"#, to: data.appendingPathComponent("relative.json"))
        try write(String(repeating: "x", count: 300_000), to: data.appendingPathComponent("large.json"))
        let outside = home.appendingPathComponent("outside.json")
        try write(#"{"id":"outside","directory":"/project","title":"Private"}"#, to: outside)
        try FileManager.default.createSymbolicLink(at: data.appendingPathComponent("link.json"), withDestinationURL: outside)
        let index = ExternalSessionIndex()
        try await index.refresh(roots: roots)
        let page = await index.page()
        XCTAssertEqual(page.total, 0)
        XCTAssertTrue(page.unavailableProviders.contains(.openCode))
        XCTAssertFalse(ExternalConversationID.valid("id;command"))
        XCTAssertFalse(ExternalConversationID.valid(String(repeating: "a", count: 129)))
        XCTAssertFalse(ExternalConversationID(provider: .gemini, sessionID: "valid").isValid)
    }

    func testLargeJSONLBoundedReadKeepsOriginalIdentityAndLatestTitle() throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("record.jsonl")
        let header = #"{"type":"user","sessionId":"abc","cwd":"/original","message":{"content":"Initial"}}"# + "\n"
        let large = String(repeating: "x", count: 350_000) + "\n"
        let end = #"{"type":"custom-title","sessionId":"abc","cwd":"/later","customTitle":"Updated"}"#
        try write(header + large + end, to: file)
        let item = try XCTUnwrap(ExternalSessionFile.read(file, provider: .claude, modified: Date()))
        XCTAssertEqual(item.directory, "/original")
        XCTAssertEqual(item.title, "Updated")
    }

    func testResumeReferenceRevalidatesSourceAndRoot() async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let roots = ExternalSessionRoots(home: home)
        let project = home.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let record = roots.claude.appendingPathComponent("projects/one/s.jsonl")
        try write("{\"type\":\"user\",\"sessionId\":\"session_1\",\"cwd\":\"\(project.path)\"}", to: record)
        let index = ExternalSessionIndex()
        try await index.refresh(roots: roots)
        let page = await index.page()
        XCTAssertTrue(page.availableDirectories.contains(project.path))
        let id = ExternalConversationID(provider: .claude, sessionID: "session_1")
        let candidate = await index.reference(for: id)
        let ref = try XCTUnwrap(candidate)
        let accepted = try await index.verify(ref, roots: roots)
        XCTAssertTrue(accepted)
        let wrong = ExternalConversationReference(id: id, directory: ref.directory, storageRoot: "/wrong")
        let rejected = try await index.verify(wrong, roots: roots)
        XCTAssertFalse(rejected)
        try FileManager.default.removeItem(at: record)
        let vanished = try await index.verify(ref, roots: roots)
        XCTAssertFalse(vanished)
    }

    func testCancelledRefreshDoesNotPublishPartialIndex() async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let index = ExternalSessionIndex()
        let roots = ExternalSessionRoots(home: home)
        let task = Task { try Task.checkCancellation(); try await index.refresh(roots: roots) }
        task.cancel()
        do { try await task.value; XCTFail("expected cancellation") } catch is CancellationError {}
        let page = await index.page()
        XCTAssertEqual(page.total, 0)
    }
}
