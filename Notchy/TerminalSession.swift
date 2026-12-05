import Foundation

nonisolated enum TerminalStatus: Equatable, Sendable {
    /// Default — no special activity detected
    case idle
    case unknown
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

    enum DeliveryPhase: String, Codable, Equatable {
        case preparing, sent, uncertain
    }

    let id: UUID
    var prompt: String
    var state: State
    var paneId: UUID?
    var agentInstanceId: UUID?
    var deliveryPhase: DeliveryPhase?

    init(id: UUID = UUID(), prompt: String, state: State = .queued, paneId: UUID? = nil) {
        self.id = id
        self.prompt = prompt
        self.state = state
        self.paneId = paneId
    }
}

/// Pure state transitions for a per-session agent prompt queue.
nonisolated struct AgentTaskQueue: Codable, Equatable, Sendable {
    static let maxPending = 100
    static let maxFinished = 100
    static let maxPromptBytes = 64 * 1024
    static let maxTotalPromptBytes = 4 * 1024 * 1024

    enum Rejection: Equatable {
        case emptyPrompt, promptTooLarge, pendingLimit, textLimit
    }

    private(set) var tasks: [QueuedAgentTask] = []
    private(set) var wasNormalized = false

    var pendingCount: Int { tasks.filter { $0.state == .queued }.count }
    var runningTask: QueuedAgentTask? { tasks.first { $0.state == .running } }
    var totalPromptBytes: Int { tasks.reduce(0) { $0 + $1.prompt.utf8.count } }
    var needsRecoveryBackup: Bool {
        if wasNormalized { return true }
        var recovered = self
        recovered.recoverAfterRestart()
        return recovered.tasks.count != tasks.count
    }

    init() {}

    private enum CodingKeys: String, CodingKey { case tasks }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var input = try container.nestedUnkeyedContainer(forKey: .tasks)
        var pending: [QueuedAgentTask] = []
        var finished: [QueuedAgentTask] = []
        var running: QueuedAgentTask?
        var pendingBytes = 0
        var finishedBytes = 0
        var decodedCount = 0
        var positions: [UUID: Int] = [:]
        while !input.isAtEnd {
            var task = try input.decode(QueuedAgentTask.self)
            decodedCount += 1
            guard task.prompt.utf8.count <= Self.maxPromptBytes else { continue }
            let clean = ShellSafety.sanitizePastedText(task.prompt).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            if clean != task.prompt { wasNormalized = true; task.prompt = clean }
            guard running?.id != task.id,
                  !pending.contains(where: { $0.id == task.id }),
                  !finished.contains(where: { $0.id == task.id }) else { continue }
            let bytes = task.prompt.utf8.count
            switch task.state {
            case .running:
                if running == nil { running = task; positions[task.id] = decodedCount }
            case .queued:
                if pending.count < Self.maxPending && pendingBytes + bytes <= Self.maxTotalPromptBytes {
                    pending.append(task)
                    positions[task.id] = decodedCount
                    pendingBytes += bytes
                }
            case .completed, .cancelled:
                finished.append(task)
                positions[task.id] = decodedCount
                finishedBytes += bytes
                while finished.count > Self.maxFinished || finishedBytes > Self.maxTotalPromptBytes {
                    let removed = finished.removeFirst()
                    finishedBytes -= removed.prompt.utf8.count
                    positions.removeValue(forKey: removed.id)
                }
            }
        }
        let runningBytes = running?.prompt.utf8.count ?? 0
        while pendingBytes + runningBytes > Self.maxTotalPromptBytes {
            pendingBytes -= pending.removeLast().prompt.utf8.count
        }
        while pendingBytes + runningBytes + finishedBytes > Self.maxTotalPromptBytes {
            finishedBytes -= finished.removeFirst().prompt.utf8.count
        }
        // Active work takes precedence over history when importing older stores.
        tasks = ((running.map { [$0] } ?? []) + pending + finished)
            .sorted { positions[$0.id, default: 0] < positions[$1.id, default: 0] }
        wasNormalized = wasNormalized || tasks.count != decodedCount
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tasks, forKey: .tasks)
    }

    func rejection(for prompt: String) -> Rejection? {
        guard prompt.utf8.count <= Self.maxPromptBytes else { return .promptTooLarge }
        let clean = ShellSafety.sanitizePastedText(prompt).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return .emptyPrompt }
        guard pendingCount < Self.maxPending else { return .pendingLimit }
        let activeBytes = tasks.filter { $0.state == .queued || $0.state == .running }
            .reduce(0) { $0 + $1.prompt.utf8.count }
        return activeBytes + clean.utf8.count <= Self.maxTotalPromptBytes ? nil : .textLimit
    }

    @discardableResult
    mutating func enqueue(_ prompt: String, forPane paneId: UUID? = nil) -> Rejection? {
        if let reason = rejection(for: prompt) { return reason }
        let clean = ShellSafety.sanitizePastedText(prompt).trimmingCharacters(in: .whitespacesAndNewlines)
        tasks.append(QueuedAgentTask(prompt: clean, paneId: paneId))
        pruneFinished()
        return nil
    }

    private mutating func pruneFinished() {
        var finishedCount = tasks.filter { $0.state == .completed || $0.state == .cancelled }.count
        var bytes = totalPromptBytes
        while finishedCount > Self.maxFinished || bytes > Self.maxTotalPromptBytes {
            guard let index = tasks.firstIndex(where: { $0.state == .completed || $0.state == .cancelled }) else { break }
            bytes -= tasks.remove(at: index).prompt.utf8.count
            finishedCount -= 1
        }
    }

    fileprivate mutating func prepareNext(to endpoint: AgentQueueEndpoint) -> QueuedAgentTask? {
        guard runningTask == nil, endpoint.canSend,
              let index = tasks.firstIndex(where: { $0.state == .queued }),
              tasks[index].paneId == endpoint.paneId else { return nil }
        // Reserve before I/O so later snapshots cannot put this task back in FIFO.
        tasks[index].state = .running
        tasks[index].agentInstanceId = endpoint.instanceId
        tasks[index].deliveryPhase = .preparing
        return tasks[index]
    }

    fileprivate mutating func sendPrepared(_ taskId: UUID, to endpoint: AgentQueueEndpoint,
                                          send: (String) -> Bool) -> Bool {
        guard let index = tasks.firstIndex(where: { $0.id == taskId && $0.state == .running && $0.deliveryPhase == .preparing }),
              tasks[index].paneId == endpoint.paneId,
              tasks[index].agentInstanceId == endpoint.instanceId, endpoint.canSend,
              let packet = AgentPromptPolicy.packet(for: tasks[index].prompt) else { return false }
        tasks[index].deliveryPhase = .sent
        return send(packet)
    }

    func retryPrompt(for taskId: UUID) -> String? {
        tasks.first { $0.id == taskId && $0.state == .cancelled && $0.deliveryPhase == .uncertain }?.prompt
    }

    mutating func finishRunning(paneId: UUID, instanceId: UUID) -> QueuedAgentTask? {
        guard let index = tasks.firstIndex(where: { $0.state == .running && $0.paneId == paneId && $0.agentInstanceId == instanceId && $0.deliveryPhase != .preparing }) else { return nil }
        var completed = tasks.remove(at: index)
        completed.state = .completed
        tasks.append(completed)
        pruneFinished()
        return completed
    }

    mutating func cancelRunning() -> QueuedAgentTask? {
        guard let index = tasks.firstIndex(where: { $0.state == .running }) else { return nil }
        var cancelled = tasks.remove(at: index)
        cancelled.state = .cancelled
        cancelled.deliveryPhase = .uncertain
        tasks.append(cancelled)
        pruneFinished()
        return cancelled
    }

    mutating func cancelTasks(forPane paneId: UUID) {
        cancelTasks { $0.paneId == paneId && [.queued, .running].contains($0.state) }
    }

    mutating func recoverAfterRestart() {
        cancelTasks { $0.state == .running || ($0.state == .queued && $0.paneId == nil) }
    }

    private mutating func cancelTasks(where shouldCancel: (QueuedAgentTask) -> Bool) {
        let cancelled = tasks.filter(shouldCancel).map { task in
            var task = task
            if task.state == .running { task.deliveryPhase = .uncertain }
            task.state = .cancelled
            return task
        }
        tasks.removeAll(where: shouldCancel)
        tasks.append(contentsOf: cancelled.filter { $0.deliveryPhase != .uncertain })
        tasks.append(contentsOf: cancelled.filter { $0.deliveryPhase == .uncertain })
        pruneFinished()
    }

}

nonisolated struct AgentQueueDeliveryIntent: Sendable {
    let sessionId: UUID
    let generation: Int
    let task: QueuedAgentTask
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
    var plainShellOnly = false
    var createdAt: Date

    // Split pane support
    var splitRoot: SplitNode
    var focusedPaneId: UUID
    var paneStatuses: [UUID: TerminalStatus] = [:]
    var paneOwners: [UUID: TerminalOwner] = [:]
    var conversationRefs: [UUID: ExternalConversationReference] = [:]
    var authorizedConversationPanes: Set<UUID> = []

    func requiresConversationResume(_ paneId: UUID) -> Bool {
        conversationRefs[paneId] != nil && !authorizedConversationPanes.contains(paneId)
    }

    mutating func authorizeConversation(_ reference: ExternalConversationReference, paneId: UUID) {
        guard reference.isValid, splitRoot.containsPane(paneId) else { return }
        conversationRefs[paneId] = reference
        authorizedConversationPanes.insert(paneId)
        splitRoot = splitRoot.updatingWorkingDirectory(paneId, to: reference.directory)
        taskQueue.cancelTasks(forPane: paneId)
    }

    mutating func forgetConversation(_ paneId: UUID) {
        conversationRefs.removeValue(forKey: paneId)
        authorizedConversationPanes.remove(paneId)
    }

    var paneWorkingStartedAt: [UUID: Date] = [:]
    var paneStatusChangedAt: [UUID: Date] = [:]
    var paneLastEvent: [UUID: String] = [:]

    mutating func acknowledgeCompletions(at date: Date = Date()) {
        for pane in paneStatuses.keys where paneStatuses[pane] == .taskCompleted {
            paneStatuses[pane] = .idle
            paneStatusChangedAt[pane] = date
        }
    }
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

    mutating func clearPaneActivity(_ paneId: UUID) {
        paneOwners.removeValue(forKey: paneId)
        paneStatuses.removeValue(forKey: paneId)
        paneWorkingStartedAt.removeValue(forKey: paneId)
        paneStatusChangedAt.removeValue(forKey: paneId)
        paneLastEvent.removeValue(forKey: paneId)
    }

    func reviewablePane(_ paneId: UUID, notifiedInstance: UUID, liveInstance: UUID?) -> Bool {
        !isSleeping && splitRoot.containsPane(paneId) && notifiedInstance == liveInstance
    }

    var waitingPaneForReview: UUID? {
        if paneStatuses[focusedPaneId] == .waitingForInput { return focusedPaneId }
        return splitRoot.allPaneIds.first { paneStatuses[$0] == .waitingForInput }
    }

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
            case .working: rank = 5
            case .waitingForInput: rank = 4
            case .unknown: rank = 3
            case .taskCompleted: rank = 2
            case .interrupted: rank = 1
            case .idle, .sleeping: rank = 0
            }
            if rank > best {
                best = rank
                if rank == 5 { break }
            }
        }
        switch best {
        case 5: return .working
        case 4: return .waitingForInput
        case 3: return .unknown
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

    mutating func prepareQueuedDelivery(to endpoint: AgentQueueEndpoint) -> AgentQueueDeliveryIntent? {
        guard !isSleeping, splitRoot.allPaneIds.contains(endpoint.paneId),
              let task = taskQueue.prepareNext(to: endpoint) else { return nil }
        return AgentQueueDeliveryIntent(sessionId: id, generation: generation, task: task)
    }

    @discardableResult
    mutating func finishQueuedDelivery(_ intent: AgentQueueDeliveryIntent, persisted: Bool,
                                      to endpoint: AgentQueueEndpoint?, send: (String) -> Bool) -> Bool {
        guard id == intent.sessionId, taskQueue.runningTask?.id == intent.task.id,
              taskQueue.runningTask?.deliveryPhase == .preparing else { return false }
        guard persisted, !isSleeping, generation == intent.generation,
              let endpoint, splitRoot.allPaneIds.contains(endpoint.paneId),
              endpoint.paneId == intent.task.paneId, endpoint.instanceId == intent.task.agentInstanceId,
              endpoint.canSend else {
            _ = taskQueue.cancelRunning()
            return false
        }
        let sent = taskQueue.sendPrepared(intent.task.id, to: endpoint, send: send)
        if !sent, taskQueue.runningTask?.id == intent.task.id {
            _ = taskQueue.cancelRunning()
        }
        return sent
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
        self.plainShellOnly = persisted.plainShellOnly ?? false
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
        let panes = Set(splitRoot.allPaneIds)
        conversationRefs = (persisted.conversationRefs ?? [:]).filter { panes.contains($0.key) }
        for paneId in conversationRefs.keys { taskQueue.cancelTasks(forPane: paneId) }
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
    let conversationRefs: [UUID: ExternalConversationReference]?
    let plainShellOnly: Bool?

    init(id: UUID, projectName: String, projectPath: String?, workingDirectory: String,
         splitRoot: SplitNode?, focusedPaneId: UUID?, isSleeping: Bool?,
         notificationsMuted: Bool?, customCommand: String?, worktreeBranch: String?,
         worktreeRepoRoot: String?, createdAt: Date?, taskQueue: AgentTaskQueue? = nil,
         lastCompletedSummary: String? = nil, conversationRefs: [UUID: ExternalConversationReference]? = nil, plainShellOnly: Bool? = nil) {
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
        self.conversationRefs = conversationRefs
        self.plainShellOnly = plainShellOnly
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
            lastCompletedSummary: s.lastCompletedSummary,
            conversationRefs: s.conversationRefs.isEmpty ? nil : s.conversationRefs,
            plainShellOnly: s.plainShellOnly ? true : nil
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


nonisolated struct ClosedTabStack: Sendable {
    private struct Snapshot: Sendable {
        let name: String
        let projectPath: String?
        let directory: String
        let layout: SplitNode
        let focus: UUID
        let references: [UUID: ExternalConversationReference]
        let muted: Bool
        let worktreeBranch: String?
        let worktreeRepoRoot: String?
    }

    private var entries: [Snapshot] = []
    private let limit: Int

    init(limit: Int = 20) { self.limit = max(1, min(limit, 50)) }
    var count: Int { entries.count }

    mutating func push(_ session: TerminalSession) {
        entries.append(Snapshot(name: session.projectName, projectPath: session.projectPath,
                                directory: session.workingDirectory, layout: session.splitRoot, focus: session.focusedPaneId,
                                references: session.conversationRefs, muted: session.notificationsMuted,
                                worktreeBranch: session.worktreeBranch, worktreeRepoRoot: session.worktreeRepoRoot))
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
    }

    mutating func pop() -> TerminalSession? {
        guard let entry = entries.popLast() else { return nil }
        var reopened = TerminalSession(projectName: entry.name, projectPath: entry.projectPath,
                                       workingDirectory: entry.directory, started: true,
                                       worktreeBranch: entry.worktreeBranch, worktreeRepoRoot: entry.worktreeRepoRoot)
        reopened.splitRoot = entry.layout.clonedWithFreshIds()
        let mapping = Dictionary(uniqueKeysWithValues: zip(entry.layout.allPaneIds, reopened.splitRoot.allPaneIds))
        reopened.focusedPaneId = mapping[entry.focus] ?? reopened.splitRoot.allPaneIds.first ?? reopened.focusedPaneId
        for (old, reference) in entry.references {
            if let new = mapping[old] { reopened.conversationRefs[new] = reference }
        }
        reopened.notificationsMuted = entry.muted
        reopened.plainShellOnly = true
        return reopened
    }
}


nonisolated struct AgentAttentionEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let sessionId: UUID
    let provider: AgentProvider?
    let project: String
    let directory: String
    let status: TerminalStatus
    let since: Date
    let lastEvent: String?
    let conversation: ExternalConversationReference?

    var priority: Int {
        switch status {
        case .waitingForInput: return 0
        case .working: return 1
        case .taskCompleted: return 2
        case .unknown: return 3
        case .interrupted: return 4
        default: return 5
        }
    }

    func elapsed(at date: Date) -> Int {
        max(0, Int(min(date.timeIntervalSince(since), 31_536_000)))
    }

    static func collect(from sessions: [TerminalSession]) -> [Self] {
        var rows: [Self] = []
        for session in sessions where !session.isSleeping {
            func visit(_ node: SplitNode) {
                switch node {
                case .pane(let pane, let directory):
                    let owner = session.paneOwners[pane]
                    let provider = owner?.provider ?? (session.authorizedConversationPanes.contains(pane) ? session.conversationRefs[pane]?.id.provider : nil)
                    guard provider != nil || owner == .unknown else { return }
                    let status = owner == .unknown || owner == nil ? TerminalStatus.unknown : (session.paneStatuses[pane] ?? .idle)
                    rows.append(Self(id: pane, sessionId: session.id, provider: provider,
                                     project: session.projectName, directory: directory,
                                     status: status, since: session.paneStatusChangedAt[pane] ?? session.createdAt,
                                     lastEvent: session.paneLastEvent[pane],
                                     conversation: session.authorizedConversationPanes.contains(pane) ? session.conversationRefs[pane] : nil))
                case .split(_, _, let first, let second, _):
                    visit(first)
                    visit(second)
                }
            }
            visit(session.splitRoot)
        }
        return rows.sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            if $0.since != $1.since { return $0.since < $1.since }
            return $0.id.uuidString < $1.id.uuidString
        }
    }
}
