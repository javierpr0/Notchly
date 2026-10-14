import Foundation

nonisolated enum TerminalStatus: Equatable, Sendable {
    /// Default — no special activity detected
    case idle
    /// Claude is working (status line matches token counter pattern)
    case working
    /// Claude is waiting for user input ("Esc to cancel")
    case waitingForInput
    /// Claude was interrupted by the user (Esc pressed)
    case interrupted
    /// Claude finished a task (confirmed via idle timer line after working)
    case taskCompleted
    /// Tab is sleeping — terminal process is killed to free resources.
    /// Selecting the tab wakes it (re-spawns the shell).
    case sleeping
}

/// A prompt scheduled for delivery to an interactive agent CLI.
/// Kept free of AppKit so queue rules can be tested without an app host.
nonisolated struct QueuedAgentTask: Identifiable, Codable, Equatable, Sendable {
    enum State: String, Codable, Equatable {
        case queued
        case running
        case completed
        case cancelled
    }

    let id: UUID
    var prompt: String
    var state: State
    var paneId: UUID?
    var agentInstanceId: UUID?

    init(id: UUID = UUID(), prompt: String, state: State = .queued, paneId: UUID? = nil) {
        self.id = id
        self.prompt = prompt
        self.state = state
        self.paneId = paneId
    }
}

/// Pure state transitions for a per-session agent prompt queue.
nonisolated struct AgentTaskQueue: Codable, Equatable, Sendable {
    private(set) var tasks: [QueuedAgentTask] = []

    var pendingCount: Int { tasks.filter { $0.state == .queued }.count }
    var runningTask: QueuedAgentTask? { tasks.first { $0.state == .running } }

    mutating func enqueue(_ prompt: String, forPane paneId: UUID? = nil) {
        let trimmed = ShellSafety.sanitizePastedText(prompt).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        tasks.append(QueuedAgentTask(prompt: trimmed, paneId: paneId))
    }

    mutating func submitNext(to endpoint: AgentQueueEndpoint, send: (String) -> Bool) -> QueuedAgentTask? {
        guard runningTask == nil,
              endpoint.canSend,
              let index = tasks.firstIndex(where: { $0.state == .queued }),
              tasks[index].paneId == endpoint.paneId,
              let packet = AgentPromptPolicy.packet(for: tasks[index].prompt),
              send(packet) else { return nil }
        tasks[index].state = .running
        tasks[index].agentInstanceId = endpoint.instanceId
        return tasks[index]
    }

    mutating func finishRunning(paneId: UUID, instanceId: UUID) -> QueuedAgentTask? {
        guard let index = tasks.firstIndex(where: { $0.state == .running && $0.paneId == paneId && $0.agentInstanceId == instanceId }) else { return nil }
        tasks[index].state = .completed
        return tasks[index]
    }

    mutating func cancelRunning() -> QueuedAgentTask? {
        guard let index = tasks.firstIndex(where: { $0.state == .running }) else { return nil }
        tasks[index].state = .cancelled
        return tasks[index]
    }

    mutating func cancelTasks(forPane paneId: UUID) {
        for index in tasks.indices where tasks[index].paneId == paneId && [.queued, .running].contains(tasks[index].state) {
            tasks[index].state = .cancelled
        }
    }

    mutating func recoverAfterRestart() {
        for index in tasks.indices where tasks[index].state == .running || (tasks[index].state == .queued && tasks[index].paneId == nil) {
            tasks[index].state = .cancelled
        }
    }
}

nonisolated struct TerminalSession: Identifiable, Sendable {
    let id: UUID
    var projectName: String
    var projectPath: String?
    var workingDirectory: String
    var hasStarted: Bool
    var generation: Int
    /// Whether the user has ever manually selected this tab
    var hasBeenSelected: Bool
    var createdAt: Date

    // Split pane support
    var splitRoot: SplitNode
    var focusedPaneId: UUID
    var paneStatuses: [UUID: TerminalStatus] = [:]
    var paneWorkingStartedAt: [UUID: Date] = [:]
    /// Ordered prompts delivered to this session's focused agent pane.
    var taskQueue = AgentTaskQueue()
    /// Short terminal-derived summary retained for the notch Copy action.
    var lastCompletedSummary: String?

    /// When true, the tab's terminal processes are killed to free resources.
    /// The pane tree and working directories are preserved so the tab can be
    /// woken later. While sleeping, no terminal view is mounted and no status
    /// detection runs.
    var isSleeping: Bool = false

    /// When true, this tab's "task done" / "needs input" notifications are
    /// suppressed. Persisted so the preference survives restarts.
    var notificationsMuted: Bool = false

    /// Set when this tab runs inside a Notchly-created git worktree.
    /// `worktreeBranch` is the branch checked out there; `worktreeRepoRoot` is
    /// the main repo it was forked from (needed to remove the worktree on close).
    var worktreeBranch: String?
    var worktreeRepoRoot: String?
    var isWorktree: Bool { worktreeBranch != nil && worktreeRepoRoot != nil }

    var checkpointDirectory: String? { projectPath }

    var worktreeHandle: WorktreeHandle? {
        guard let path = projectPath, let branch = worktreeBranch, let root = worktreeRepoRoot else { return nil }
        return WorktreeHandle(path: path, branch: branch, repoRoot: root)
    }

    /// Aggregate status across all panes. Single pass, no intermediate array:
    /// every tab render and every notch snapshot reads this property.
    var terminalStatus: TerminalStatus {
        if isSleeping { return .sleeping }
        var best = 0
        for status in paneStatuses.values {
            let rank: Int
            switch status {
            case .working: rank = 4
            case .waitingForInput: rank = 3
            case .taskCompleted: rank = 2
            case .interrupted: rank = 1
            case .idle, .sleeping: rank = 0
            }
            if rank > best {
                best = rank
                if rank == 4 { break }
            }
        }
        switch best {
        case 4: return .working
        case 3: return .waitingForInput
        case 2: return .taskCompleted
        case 1: return .interrupted
        default: return .idle
        }
    }

    /// Custom command to run instead of auto-detecting claude
    var customCommand: String?

    init(projectName: String, projectPath: String? = nil, workingDirectory: String? = nil, started: Bool = false, customCommand: String? = nil, worktreeBranch: String? = nil, worktreeRepoRoot: String? = nil) {
        self.id = UUID()
        self.projectName = projectName
        self.projectPath = projectPath
        let dir = workingDirectory ?? projectPath ?? NSHomeDirectory()
        self.workingDirectory = dir
        self.hasStarted = started
        self.generation = 0
        self.hasBeenSelected = started
        self.createdAt = Date()
        self.customCommand = customCommand
        self.worktreeBranch = worktreeBranch
        self.worktreeRepoRoot = worktreeRepoRoot

        let paneId = UUID()
        self.splitRoot = .pane(id: paneId, workingDirectory: dir)
        self.focusedPaneId = paneId
    }

    /// Restore a session from persisted data
    init(persisted: PersistedSession) {
        self.id = persisted.id
        self.projectName = persisted.projectName
        self.projectPath = persisted.projectPath
        self.workingDirectory = persisted.workingDirectory
        self.hasStarted = false
        self.generation = 0
        self.hasBeenSelected = false
        // Fall back to "now" only for payloads written before this field existed.
        self.createdAt = persisted.createdAt ?? Date()
        self.isSleeping = persisted.isSleeping ?? false
        self.notificationsMuted = persisted.notificationsMuted ?? false
        self.customCommand = persisted.customCommand
        self.worktreeBranch = persisted.worktreeBranch
        self.worktreeRepoRoot = persisted.worktreeRepoRoot
        self.taskQueue = persisted.taskQueue ?? AgentTaskQueue()
        self.taskQueue.recoverAfterRestart()
        self.lastCompletedSummary = persisted.lastCompletedSummary

        if let root = persisted.splitRoot {
            self.splitRoot = root
            self.focusedPaneId = persisted.focusedPaneId ?? root.allPaneIds.first ?? UUID()
        } else {
            // Backward compat: old data without splits
            let paneId = UUID()
            self.splitRoot = .pane(id: paneId, workingDirectory: persisted.workingDirectory)
            self.focusedPaneId = paneId
        }
    }
}

/// Lightweight Codable representation for UserDefaults persistence.
/// New fields must be optional so decoding old payloads keeps working.
nonisolated struct PersistedSession: Codable, Sendable {
    let id: UUID
    let projectName: String
    let projectPath: String?
    let workingDirectory: String
    let splitRoot: SplitNode?
    let focusedPaneId: UUID?
    let isSleeping: Bool?
    let notificationsMuted: Bool?
    let customCommand: String?
    let worktreeBranch: String?
    let worktreeRepoRoot: String?
    let createdAt: Date?
    let taskQueue: AgentTaskQueue?
    let lastCompletedSummary: String?

    init(id: UUID, projectName: String, projectPath: String?, workingDirectory: String,
         splitRoot: SplitNode?, focusedPaneId: UUID?, isSleeping: Bool?,
         notificationsMuted: Bool?, customCommand: String?, worktreeBranch: String?,
         worktreeRepoRoot: String?, createdAt: Date?, taskQueue: AgentTaskQueue? = nil,
         lastCompletedSummary: String? = nil) {
        self.id = id
        self.projectName = projectName
        self.projectPath = projectPath
        self.workingDirectory = workingDirectory
        self.splitRoot = splitRoot
        self.focusedPaneId = focusedPaneId
        self.isSleeping = isSleeping
        self.notificationsMuted = notificationsMuted
        self.customCommand = customCommand
        self.worktreeBranch = worktreeBranch
        self.worktreeRepoRoot = worktreeRepoRoot
        self.createdAt = createdAt
        self.taskQueue = taskQueue
        self.lastCompletedSummary = lastCompletedSummary
    }
}

extension PersistedSession {
    /// Captures the durable state of a live session.
    init(from s: TerminalSession) {
        self.init(
            id: s.id, projectName: s.projectName, projectPath: s.projectPath,
            workingDirectory: s.workingDirectory,
            splitRoot: s.splitRoot, focusedPaneId: s.focusedPaneId,
            isSleeping: s.isSleeping ? true : nil,
            notificationsMuted: s.notificationsMuted ? true : nil,
            customCommand: s.customCommand,
            worktreeBranch: s.worktreeBranch,
            worktreeRepoRoot: s.worktreeRepoRoot,
            createdAt: s.createdAt,
            taskQueue: s.taskQueue,
            lastCompletedSummary: s.lastCompletedSummary
        )
    }
}

/// Pure gate for promoting a working→idle pane to `taskCompleted` once the
/// confirmation window elapses. Kept side-effect-free so the notification
/// rules can be asserted directly; `SessionStore` owns the timing.
enum TaskCompletionGate {
    static func shouldConfirm(currentPaneStatus: TerminalStatus?,
                              workDuration: TimeInterval?,
                              minimumWorkDuration: TimeInterval) -> Bool {
        guard currentPaneStatus == .idle else { return false }
        guard let duration = workDuration else { return true }
        return duration >= minimumWorkDuration
    }
}

/// Per-owner bookkeeping of overlays that must keep the panel from
/// auto-hiding on resign-key. Replaces the old shared Bool that
/// `PanelContentView` and `SessionTabBar` raced on: with independent state
/// sources, last writer won and one view closing its own dialog hid the
/// panel while another view's rename field was still open.
struct DialogVisibilityRegistry: Equatable {
    private(set) var visibleOwners: Set<String> = []

    var isVisible: Bool { !visibleOwners.isEmpty }

    mutating func setVisible(_ visible: Bool, owner: String) {
        if visible {
            visibleOwners.insert(owner)
        } else {
            visibleOwners.remove(owner)
        }
    }

    /// Drops every owner registered under a prefix — used when whole
    /// subtrees (e.g. all tabs of a closed session) disappear without
    /// getting a chance to unregister themselves.
    mutating func removeAll(ownersWithPrefix prefix: String) {
        visibleOwners = visibleOwners.filter { !$0.hasPrefix(prefix) }
    }
}

/// Decides whether the coalesced output flush of a terminal pane should
/// force a full repaint. Kept pure so the repaint rules can be asserted
/// directly; `ClickThroughTerminalView` owns the timers.
enum PaneRepaintPolicy {
    static func shouldPaint(windowExists: Bool,
                            windowIsKey: Bool,
                            windowIsVisible: Bool,
                            paneRevealed: Bool) -> Bool {
        guard windowExists, windowIsVisible, paneRevealed else { return false }
        // A key window flushes dirty rects on its own; the forced full-view
        // repaint there is pure overhead on every 30 ms of output.
        return !windowIsKey
    }
}
