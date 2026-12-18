import XCTest

@MainActor
final class GitReviewTests: XCTestCase {
    func testLiteralStatusParserAndFilterSettings() throws {
        let (rows, limited) = GitReviewReader.parseStatus(" M file with spaces.swift\0A  :(glob)what\0?? new\nline.txt\0 D ../outside\0")
        XCTAssertTrue(limited)
        XCTAssertEqual(rows.map(\.path), ["file with spaces.swift", ":(glob)what", "new\nline.txt"])
        XCTAssertTrue(rows[0].unstaged)
        XCTAssertTrue(rows[1].staged)
        XCTAssertTrue(rows[2].untracked)
        let settings = try GitReviewReader.filterSettings("filter.a=b.clean\nignored\0")
        XCTAssertEqual(settings.count, 4)
        XCTAssertTrue(settings.contains { $0.0 == "filter.a=b.required" && $0.1 == "false" })
        XCTAssertThrowsError(try GitReviewReader.filterSettings("filter.clean\ninvalid\0"))
    }

    func testReadOnlyRepositoryReviewAndLiteralDiff() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("review-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let canonical = ExternalSessionRoots.canonical(root)
        func git(_ args: [String]) throws {
            let result = try ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/git"), arguments: args, directory: canonical,
                                               environment: ["PATH": "/usr/bin:/bin", "HOME": canonical.path,
                                                             "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                                                             "GIT_AUTHOR_NAME": "fixture", "GIT_AUTHOR_EMAIL": "fixture@example.invalid",
                                                             "GIT_COMMITTER_NAME": "fixture", "GIT_COMMITTER_EMAIL": "fixture@example.invalid"])
            XCTAssertEqual(result.status, 0, result.errorOutput)
        }
        try git(["init", "-q"])
        let path = "literal [name].swift"
        let file = canonical.appendingPathComponent(path)
        try Data("old\n".utf8).write(to: file)
        try git(["add", "--", path])
        try git(["commit", "-qm", "fixture"])
        try Data("staged\n".utf8).write(to: file)
        try git(["add", "--", path])
        try Data("working\n".utf8).write(to: file)
        try Data("untracked\n".utf8).write(to: canonical.appendingPathComponent(":(glob)new.txt"))
        try Data("*.swift filter=fixture diff=fixture\n".utf8).write(to: canonical.appendingPathComponent(".gitattributes"))
        // A harmless external filter that would otherwise reject reading the fixture.
        try git(["config", "filter.fixture.clean", "/usr/bin/false"])
        try git(["config", "filter.fixture.required", "true"])
        try git(["config", "diff.fixture.textconv", "/usr/bin/false"])
        let indexPath = canonical.appendingPathComponent(".git/index")
        let before = try Data(contentsOf: indexPath)
        let snapshot = try GitReviewReader.snapshot(directory: canonical.path)
        let change = try XCTUnwrap(snapshot.changes.first(where: { $0.path == path }))
        XCTAssertTrue(change.staged)
        XCTAssertTrue(change.unstaged)
        XCTAssertTrue(try GitReviewReader.patch(snapshot: snapshot, change: change, staged: true).contains("+staged"))
        XCTAssertTrue(try GitReviewReader.patch(snapshot: snapshot, change: change, staged: false).contains("+working"))
        let untracked = try XCTUnwrap(snapshot.changes.first(where: { $0.path == ":(glob)new.txt" }))
        XCTAssertTrue(try GitReviewReader.patch(snapshot: snapshot, change: untracked, staged: false).contains("+untracked"))
        XCTAssertEqual(try Data(contentsOf: indexPath), before)
        let outside = canonical.appendingPathComponent("outside-link")
        try FileManager.default.createSymbolicLink(at: outside, withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        let updated = try GitReviewReader.snapshot(directory: canonical.path)
        let link = try XCTUnwrap(updated.changes.first(where: { $0.path == "outside-link" }))
        XCTAssertThrowsError(try GitReviewReader.patch(snapshot: updated, change: link, staged: false))
    }

    func testChangeToneSeparatesAddedModifiedAndDeleted() {
        XCTAssertEqual(GitReviewChange(path: "a", index: "?", worktree: "?").tone, .added)
        XCTAssertEqual(GitReviewChange(path: "a", index: "A", worktree: " ").tone, .added)
        XCTAssertEqual(GitReviewChange(path: "a", index: " ", worktree: "M").tone, .modified)
        XCTAssertEqual(GitReviewChange(path: "a", index: "M", worktree: "M").tone, .modified)
        XCTAssertEqual(GitReviewChange(path: "a", index: " ", worktree: "D").tone, .deleted)
        XCTAssertEqual(GitReviewChange(path: "a", index: "A", worktree: "D").tone, .deleted)
    }
}
