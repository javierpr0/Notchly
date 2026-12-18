import Foundation
import Darwin

nonisolated struct GitReviewChange: Identifiable, Equatable, Sendable {
    let path: String
    let index: Character
    let worktree: Character
    var id: String { path }
    var untracked: Bool { index == "?" && worktree == "?" }
    var staged: Bool { !untracked && index != " " }
    var unstaged: Bool { untracked || worktree != " " }
    var status: String { String([index, worktree]) }

    enum Tone: Equatable { case added, modified, deleted }

    /// Deleted wins over added so a file removed after being staged reads as removed.
    var tone: Tone {
        if index == "D" || worktree == "D" { return .deleted }
        if untracked || index == "A" || worktree == "A" { return .added }
        return .modified
    }
}

nonisolated struct GitReviewSnapshot: Sendable {
    let root: String
    let changes: [GitReviewChange]
    let limited: Bool
}

nonisolated enum GitReviewReader {
    enum Failure: Error { case repository, invalidPath, configuration, unavailable, tooLarge }

    static func parseStatus(_ text: String, limit: Int = 2_000) -> ([GitReviewChange], Bool) {
        var changes: [GitReviewChange] = []
        var limited = false
        for record in text.split(separator: "\0") {
            guard record.count >= 4 else { limited = true; continue }
            let chars = record.prefix(3)
            guard chars.count == 3, chars.last == " " else { limited = true; continue }
            let path = String(record.dropFirst(3))
            guard validRelativePath(path) else { limited = true; continue }
            if changes.count >= limit { limited = true; break }
            changes.append(GitReviewChange(path: path, index: chars[chars.startIndex],
                                           worktree: chars[chars.index(after: chars.startIndex)]))
        }
        return (changes, limited)
    }

    static func validRelativePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && path.utf8.count <= 4096 &&
            !path.contains("\u{FFFD}") && !path.contains("\0") &&
            path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != ".." && $0 != "." }
    }

    private static func baseEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_LITERAL_PATHSPECS"] = "1"
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_NO_LAZY_FETCH"] = "1"
        env["GIT_NO_REPLACE_OBJECTS"] = "1"
        env["GIT_ATTR_NOSYSTEM"] = "1"
        env["LC_ALL"] = "C"
        return env
    }

    private static let options = [
        "--no-pager", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
        "-c", "core.untrackedCache=false", "-c", "protocol.allow=never", "-c", "submodule.recurse=false"
    ]

    private static func command(_ args: [String], directory: URL, env: [String: String], outputLimit: Int = 2 * 1024 * 1024) throws -> ProcessResult {
        try ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/git"),
                              arguments: options + args, directory: directory, environment: env,
                              timeout: 8, outputLimit: outputLimit, isCancelled: { Task<Never, Never>.isCancelled })
    }

    static func filterSettings(_ records: String) throws -> [(String, String)] {
        var names: Set<String> = []
        for record in records.split(separator: "\0") {
            guard let delimiter = record.firstIndex(of: "\n") else { throw Failure.configuration }
            let key = String(record[..<delimiter])
            guard key.hasPrefix("filter.") else { throw Failure.configuration }
            let driver = key.dropFirst(7)
            guard let last = driver.lastIndex(of: "."), last > driver.startIndex else { throw Failure.configuration }
            let name = String(driver[..<last])
            guard !name.isEmpty, name.utf8.count <= 256, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw Failure.configuration }
            names.insert(name)
            if names.count > 128 { throw Failure.configuration }
        }
        return names.sorted().flatMap { name in
            ["clean", "smudge", "process", "required"].map { variable in
                ("filter." + name + "." + variable, variable == "required" ? "false" : "")
            }
        }
    }

    private static func safeEnvironment(_ root: URL) throws -> [String: String] {
        var env = baseEnvironment()
        let config = try command(["config", "-z", "--get-regexp", "^filter\\..*\\.(clean|smudge|process|required)$"],
                                 directory: root, env: env, outputLimit: 256 * 1024)
        guard config.status == 0 || config.status == 1 else { throw Failure.configuration }
        var settings = try filterSettings(config.output)
        settings += [("core.fsmonitor", "false"), ("diff.external", ""), ("core.hooksPath", "/dev/null")]
        env["GIT_CONFIG_COUNT"] = String(settings.count)
        for (index, setting) in settings.enumerated() {
            env["GIT_CONFIG_KEY_\(index)"] = setting.0
            env["GIT_CONFIG_VALUE_\(index)"] = setting.1
        }
        return env
    }

    static func snapshot(directory: String) throws -> GitReviewSnapshot {
        let input = ExternalSessionRoots.canonical(URL(fileURLWithPath: directory))
        let resolved = try command(["rev-parse", "--show-toplevel"], directory: input, env: baseEnvironment())
        guard resolved.status == 0 else { throw Failure.repository }
        let path = resolved.output.trimmingCharacters(in: .newlines)
        guard path.hasPrefix("/"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw Failure.repository }
        let root = ExternalSessionRoots.canonical(URL(fileURLWithPath: path))
        guard input.path == root.path || input.path.hasPrefix(root.path + "/") else { throw Failure.repository }
        let env = try safeEnvironment(root)
        let result = try command(["status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all", "--ignore-submodules=all"],
                                 directory: root, env: env)
        guard result.status == 0 else { throw Failure.unavailable }
        let (changes, limited) = parseStatus(result.output)
        return GitReviewSnapshot(root: root.path, changes: changes, limited: limited)
    }

    static func patch(snapshot: GitReviewSnapshot, change: GitReviewChange, staged: Bool) throws -> String {
        guard snapshot.changes.contains(change), validRelativePath(change.path) else { throw Failure.invalidPath }
        let root = URL(fileURLWithPath: snapshot.root)
        guard root.path == ExternalSessionRoots.canonical(root).path else { throw Failure.invalidPath }
        let file = root.appendingPathComponent(change.path)
        // A symlink or an intermediate alias is only listed, never followed by the viewer.
        guard file.path == ExternalSessionRoots.canonical(file).path, file.path.hasPrefix(root.path + "/") else { throw Failure.invalidPath }
        var info = stat()
        if lstat(file.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= 8 * 1024 * 1024 else { throw Failure.tooLarge }
        } else if errno != ENOENT { throw Failure.unavailable }
        let env = try safeEnvironment(root)
        let args: [String]
        if change.untracked {
            args = ["diff", "--no-index", "--no-ext-diff", "--no-textconv", "--", "/dev/null", file.path]
        } else {
            args = ["diff", "--no-ext-diff", "--no-textconv", "--no-renames"] + (staged ? ["--cached"] : []) + ["--", change.path]
        }
        let result = try command(args, directory: root, env: env, outputLimit: 512 * 1024)
        guard result.status == 0 || (change.untracked && result.status == 1) else { throw Failure.unavailable }
        return result.output
    }
}
