import Foundation

nonisolated enum WorktreeError: LocalizedError {
    case invalidIdentity
    case notAGitRepo

    var errorDescription: String? {
        switch self {
        case .invalidIdentity: return "The worktree path, repository and branch do not match a managed worktree."
        case .notAGitRepo: return "Directory is not inside a git repository"
        }
    }
}

nonisolated struct WorktreeHandle: Equatable, Sendable {
    let path: String
    let branch: String
    let repoRoot: String
}

/// Creates and tears down git worktrees so a tab can run an isolated copy of a
/// repo (parallel Claude sessions without fighting over one working tree).
nonisolated final class WorktreeManager {
    static let shared = WorktreeManager()

    private let storeRoot: String
    private let gitCommand: GitRunner.Command

    init(storeRoot: String = (NSHomeDirectory() as NSString).appendingPathComponent(".notchly/worktrees"),
         gitCommand: @escaping GitRunner.Command = GitRunner.run) {
        self.storeRoot = storeRoot
        self.gitCommand = gitCommand
    }

    @discardableResult
    private func git(_ args: [String], in directory: String) throws -> String {
        try gitCommand(args, directory, nil)
    }

    /// Top level of the repo that contains `directory`, or nil if not a repo.
    func repoRoot(for directory: String) -> String? {
        try? git(["rev-parse", "--show-toplevel"], in: directory)
    }

    /// Creates a worktree off the current HEAD of the repo containing `directory`.
    /// Branch: `notchly/<name>-<6hex>`, checked out at `~/.notchly/worktrees/<repo>/<name>-<6hex>`.
    func createWorktree(forRepoAt directory: String, name: String) throws -> WorktreeHandle {
        guard let root = repoRoot(for: directory) else { throw WorktreeError.notAGitRepo }

        let base = { () -> String in
            let s = CheckpointManager.sanitizeRefComponent(name)
            return s.isEmpty ? "wt" : s
        }()
        let suffix = String(UUID().uuidString.prefix(6)).lowercased()
        let leaf = "\(base)-\(suffix)"
        let branch = "notchly/\(leaf)"

        let repoName = CheckpointManager.sanitizeRefComponent((root as NSString).lastPathComponent)
        let parent = (storeRoot as NSString).appendingPathComponent(repoName.isEmpty ? "repo" : repoName)
        let path = (parent as NSString).appendingPathComponent(leaf)
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)

        try git(["worktree", "add", path, "-b", branch], in: root)
        return WorktreeHandle(path: path, branch: branch, repoRoot: root)
    }

    /// True when the worktree has uncommitted changes — used to warn before discard.
    func hasUncommittedChanges(at path: String) -> Bool {
        guard let out = try? git(["status", "--porcelain"], in: path) else { return false }
        return !out.isEmpty
    }

    func discardWorktree(_ handle: WorktreeHandle) throws {
        let path = URL(fileURLWithPath: handle.path).standardizedFileURL.resolvingSymlinksInPath().path
        let managedRoot = URL(fileURLWithPath: storeRoot).standardizedFileURL.resolvingSymlinksInPath().path
        guard path.hasPrefix(managedRoot + "/"),
              handle.branch == "notchly/" + (path as NSString).lastPathComponent,
              let actualRoot = repoRoot(for: handle.repoRoot),
              URL(fileURLWithPath: actualRoot).resolvingSymlinksInPath().path
                == URL(fileURLWithPath: handle.repoRoot).standardizedFileURL.resolvingSymlinksInPath().path else {
            throw WorktreeError.invalidIdentity
        }
        let listing = try git(["worktree", "list", "--porcelain", "-z"], in: handle.repoRoot)
        let registered = listing.components(separatedBy: "\0\0").contains { record in
            let fields = record.components(separatedBy: "\0")
            guard let entry = fields.first, entry.hasPrefix("worktree ") else { return false }
            let registeredPath = URL(fileURLWithPath: String(entry.dropFirst(9)))
                .standardizedFileURL.resolvingSymlinksInPath().path
            return registeredPath == path && fields.contains("branch refs/heads/\(handle.branch)")
        }
        guard registered else { throw WorktreeError.invalidIdentity }
        try git(["worktree", "remove", "--force", "--", path], in: handle.repoRoot)
        try git(["branch", "-D", "--", handle.branch], in: handle.repoRoot)
    }
}
