import AppKit
import AVFoundation
import SwiftUI
import UserNotifications
import os

private let logger = Logger(subsystem: "com.notchly", category: "SessionStore")

/// Shared identifiers for the macOS notifications that carry a "View" action
/// back to a specific session (registered in AppDelegate, set in SessionStore).
enum AppNotification {
    static let sessionCategory = "NOTCHY_SESSION"
    static let sessionIdKey = "sessionId"
    static let paneIdKey = "paneId"
    static let instanceIdKey = "instanceId"
}

extension Notification.Name {
    static let NotchyShowPanel = Notification.Name("NotchyShowPanel")
    static let NotchyHidePanel = Notification.Name("NotchyHidePanel")
    static let NotchyExpandPanel = Notification.Name("NotchyExpandPanel")
    static let NotchyNotchStatusChanged = Notification.Name("NotchyNotchStatusChanged")
    static let NotchyCheckForUpdates = Notification.Name("NotchyCheckForUpdates")
}

@Observable
@MainActor
class SessionStore {
    static let shared = SessionStore()

    var sessions: [TerminalSession] = []
    var activeSessionId: UUID?
    var showAttentionCenter = false
    var showQuotaCenter = false
    let quotaCache = ProviderQuotaCache()
    /// Sessions with output that arrived while they were not the active tab.
    /// Ephemeral (not persisted); cleared when the user opens the tab.
    var unreadSessionIds: Set<UUID> = []
    var isPinned: Bool = {
        if UserDefaults.standard.object(forKey: "isPinned") == nil { return true }
        return UserDefaults.standard.bool(forKey: "isPinned")
    }() {
        didSet {
            UserDefaults.standard.set(isPinned, forKey: "isPinned")
        }
    }
    /// When true, sleeping tabs are hidden from the tab strip (still in the
    /// sessions list, accessible via the "💤 N" pill or the menu bar item).
    var hideSleepingTabs: Bool = UserDefaults.standard.bool(forKey: "hideSleepingTabs") {
        didSet {
            UserDefaults.standard.set(hideSleepingTabs, forKey: "hideSleepingTabs")
        }
    }
    /// User-adjustable background opacity for the whole panel (chrome,
    /// terminal area, file preview) — the desktop shows through below 1.0.
    /// Floor of 0.5 keeps text readable. Surfaced in settings as
    /// "Transparency" (1 − opacity).
    var panelOpacity: Double = {
        let stored = UserDefaults.standard.object(forKey: "panelOpacity") as? Double
        return min(max(stored ?? 1.0, 0.5), 1.0)
    }() {
        didSet {
            UserDefaults.standard.set(panelOpacity, forKey: "panelOpacity")
            TerminalManager.shared.refreshPanelOpacity()
        }
    }
    /// Blur intensity (0–1) applied behind the panel while transparency is
    /// active. Implemented as the NSVisualEffectView's alpha: 0 = sharp
    /// see-through, 1 = full frosted glass.
    var panelBlur: Double = {
        let stored = UserDefaults.standard.object(forKey: "panelBlur") as? Double
        return min(max(stored ?? 1.0, 0.0), 1.0)
    }() {
        didSet {
            UserDefaults.standard.set(panelBlur, forKey: "panelBlur")
        }
    }
    var isTerminalExpanded = true
    var isWindowFocused = true
    /// True while any overlay that must survive resign-key is open. Derived
    /// from per-owner registrations — see DialogVisibilityRegistry.
    var isShowingDialog: Bool { dialogRegistry.isVisible }
    var showCommandPalette = false
    /// Non-nil while the inline file preview overlay is open (⌘-click on a path).
    var filePreviewEpoch = UUID()
    var filePreview: FilePreviewRequest? { didSet { filePreviewEpoch = UUID() } }
    var currentTheme: TerminalTheme = TerminalTheme.theme(forId: TerminalManager.shared.currentThemeId)

    /// The most recent checkpoint for the active session, used to show the undo button
    private var checkpointRefreshID = UUID()
    var lastCheckpoint: Checkpoint?
    /// Project name associated with lastCheckpoint
    var lastCheckpointProjectName: String?
    /// Project directory associated with lastCheckpoint
    var lastCheckpointProjectDir: String?

    /// Non-nil while a checkpoint operation is in progress (e.g. "Taking checkpoint…", "Restoring checkpoint…")
    var checkpointStatus: String?

    /// Activity token to prevent macOS idle sleep while Claude is working
    private var sleepActivity: NSObjectProtocol?

    /// Completion info from terminal status detection (populated by TerminalManager)
    var paneCompletionInfo: [UUID: PaneCompletionInfo] = [:]

    /// Sound playback
    private var activePlayers: [AVAudioPlayer] = []
    private var lastSoundPlayedAt: Date = .distantPast

    var activeSession: TerminalSession? {
        sessions.first { $0.id == activeSessionId }
    }

    /// The status color for the notch (matches tab bar colors)
    var notchStatusColor: NSColor {
        guard let session = activeSession else { return .systemGreen }
        switch session.terminalStatus {
        case .waitingForInput: return .systemRed
        case .working: return .systemYellow
        case .sleeping, .unknown: return .systemGray
        case .idle, .interrupted, .taskCompleted: return .systemGreen
        }
    }

    /// Tasks whose working phase was shorter than this don't emit a
    /// "task completed" pill/notification — avoids noise from trivial commands.
    private static let minTaskWorkDuration: TimeInterval = 7
    /// Window a pane must stay idle after working before it is promoted to
    /// taskCompleted — avoids false positives from brief idle flickers.
    private static let confirmationDelay: Duration = .seconds(3)
    private static let persistDebounceInterval: TimeInterval = 1.5

    private var persistDebounceTask: DispatchWorkItem?
    /// Set once the first successful file write has retired the legacy
    /// UserDefaults blob.
    private var hasMigratedLegacyStore = false
    private var persistenceIsReadOnly = false
    var queueRecoveryBackupURL: URL?
    var fileAccessIssue: FileAccessIssue?

    private func recordFileAccessIssue(_ error: Error, operation: FileAccessIssue.Operation, directory: String? = nil) {
        let url = directory.map { URL(fileURLWithPath: $0) } ?? SessionPersistence.fileURL
        if let issue = FileAccessIssue.from(error, operation: operation, url: url) { fileAccessIssue = issue }
    }
    /// Overlay owners keeping the panel open across resign-key. Views report
    /// through `setDialogVisible(_:owner:)` instead of writing a shared Bool.
    private var dialogRegistry = DialogVisibilityRegistry()

    /// Registers/unregisters an overlay owner and recomputes the aggregate.
    func setDialogVisible(_ visible: Bool, owner: String) {
        dialogRegistry.setVisible(visible, owner: owner)
    }

    /// Drops overlay registrations owned by a closed session's tabs — their
    /// views are gone and will never report `false`.
    private func dropDialogOwners(forSession id: UUID) {
        dialogRegistry.removeAll(ownersWithPrefix: "tab.\(id.uuidString)")
    }
    /// Pending working→idle confirmation tasks keyed by pane. One per pane,
    /// cancelled before rescheduling and on pane teardown — rapid status
    /// flicker must not accumulate detached sleepers.
    private var completionTransitionTasks: [UUID: Task<Void, Never>] = [:]

    private let sessionFiles = SessionFileStore()
    let externalSessions = ExternalSessionIndex()
    var conversationErrors: [UUID: String] = [:]
    private(set) var imageAttachments: [UUID: ImageAttachment] = [:]
    private var imageAttachmentOrder: [UUID] = []

    func beginImageAttachment(_ attachment: ImageAttachment, pane: UUID) {
        clearImageAttachment(pane)
        imageAttachments[pane] = attachment
        imageAttachmentOrder.append(pane)
        while imageAttachmentOrder.count > 8 { clearImageAttachment(imageAttachmentOrder[0]) }
    }

    func setImageThumbnail(_ thumbnail: CGImage?, pane: UUID, receipt: UUID) {
        guard imageAttachments[pane]?.id == receipt else { return }
        imageAttachments[pane]?.thumbnail = thumbnail
    }

    func observeImageAttachment(pane: UUID, instance: UUID, rows: [String]) {
        guard var value = imageAttachments[pane], value.instanceId == instance else { return }
        let previous = value.token
        let ambiguous = value.ambiguous
        value.observe(rows)
        if previous != value.token || ambiguous != value.ambiguous { imageAttachments[pane] = value }
    }

    func clearImageAttachment(_ pane: UUID) {
        imageAttachments.removeValue(forKey: pane)
        imageAttachmentOrder.removeAll { $0 == pane }
    }

    private var closedTabs = ClosedTabStack()
    private var previousOutputCache = RecentOutputCache()
    private var previousOutputTokens: [UUID: UUID] = [:]
    private var previousOutputEpoch = PrivacyPreferences.shared.snapshot.historyEpoch
    private var previousOutputObserver: NSObjectProtocol?

    func previousOutput(for pane: UUID) -> String? {
        let policy = PrivacyPreferences.shared.snapshot
        guard policy.values.terminalOutput, !policy.isErasing, policy.historyEpoch == previousOutputEpoch else { return nil }
        return previousOutputCache[pane]
    }

    func capturePreviousOutput(for pane: UUID) {
        clearPreviousOutput(for: pane)
        let policy = PrivacyPreferences.shared.snapshot
        if policy.historyEpoch != previousOutputEpoch {
            previousOutputEpoch = policy.historyEpoch
            previousOutputTokens.removeAll()
            previousOutputCache.clear()
        }
        guard policy.values.terminalOutput, !policy.isErasing else { return }
        let token = UUID()
        previousOutputTokens[pane] = token
        SessionHistoryManager.shared.readRecentHistoryAsync(for: pane) { [weak self] result in
            guard let self, self.previousOutputTokens[pane] == token,
                  PrivacyPreferences.shared.snapshot.historyEpoch == policy.historyEpoch,
                  PrivacyPreferences.shared.snapshot.values.terminalOutput,
                  !PrivacyPreferences.shared.snapshot.isErasing else { return }
            self.previousOutputTokens.removeValue(forKey: pane)
            if case .success(let text) = result { self.previousOutputCache.set(text, for: pane) }
        }
    }

    func clearPreviousOutput(for pane: UUID) {
        previousOutputTokens.removeValue(forKey: pane)
        previousOutputCache.remove(pane)
    }

    var canReopenClosedTab: Bool { closedTabs.count > 0 }
    private var isRestoringSessions = true

    init() {
        previousOutputObserver = NotificationCenter.default.addObserver(forName: .notchlyPrivacyChanged,
                                                                        object: PrivacyPreferences.shared, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let epoch = PrivacyPreferences.shared.snapshot.historyEpoch
                guard epoch != self.previousOutputEpoch else { return }
                self.previousOutputEpoch = epoch
                self.previousOutputTokens.removeAll()
                self.previousOutputCache.clear()
                self.imageAttachments.removeAll()
                self.imageAttachmentOrder.removeAll()
            }
        }
        requestNotificationPermission()
        Task {
            await PrivacyPreferences.shared.initializeIfNeeded()
            await restoreSessions()
            isRestoringSessions = false
            if sessions.isEmpty { createQuickSession() }
            else { persistSessions() }
        }
    }

    // MARK: - Native Notifications

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func sendNotification(title: String, body: String, sessionId: UUID, paneId: UUID) {
        guard !isWindowFocused else { return }
        guard sessions.first(where: { $0.id == sessionId })?.notificationsMuted == false,
              let instanceId = TerminalManager.shared.terminalInstance(for: paneId) else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = AppNotification.sessionCategory
        content.userInfo = [
            AppNotification.sessionIdKey: sessionId.uuidString,
            AppNotification.paneIdKey: paneId.uuidString,
            AppNotification.instanceIdKey: instanceId.uuidString
        ]
        let request = UNNotificationRequest(identifier: paneId.uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func clearPaneNotification(_ paneId: UUID) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [paneId.uuidString])
        center.removeDeliveredNotifications(withIdentifiers: [paneId.uuidString])
    }

    func reviewNotification(sessionId: UUID, paneId: UUID, instanceId: UUID) -> Bool {
        guard let session = sessions.first(where: { $0.id == sessionId }),
              session.reviewablePane(paneId, notifiedInstance: instanceId,
                                     liveInstance: TerminalManager.shared.terminalInstance(for: paneId)) else { return false }
        selectSession(sessionId)
        focusPane(paneId)
        return true
    }

    func reviewWaitingPane(_ sessionId: UUID) {
        guard let session = sessions.first(where: { $0.id == sessionId }),
              let paneId = session.waitingPaneForReview,
              let instanceId = TerminalManager.shared.terminalInstance(for: paneId),
              reviewNotification(sessionId: sessionId, paneId: paneId, instanceId: instanceId) else { return }
        NotificationCenter.default.post(name: .NotchyShowPanel, object: nil)
    }

    // MARK: - Agent task queue and notch actions

    private var agentQueuePhases: [UUID: AgentQueuePhase] = [:]
    private var pendingAgentDelivery: AgentQueueDeliveryIntent?
    private var isTerminating = false
    var queuePersistenceUnavailable: Bool { persistenceIsReadOnly || isRestoringSessions }
    var queueDeliveryPaused = false

    var canEnqueueTask: Bool {
        guard !persistenceIsReadOnly, !isRestoringSessions, !isTerminating,
              let paneId = activeSession?.focusedPaneId, let phase = agentQueuePhases[paneId] else { return false }
        return phase != .unmanaged && phase != .stopped && TerminalManager.shared.managedAgentInstance(for: paneId) != nil
    }

    @discardableResult
    func enqueueTask(_ prompt: String, for sessionId: UUID? = nil) -> Bool {
        let id = sessionId ?? activeSessionId
        guard !persistenceIsReadOnly, !isRestoringSessions, !isTerminating,
              let id, let index = sessions.firstIndex(where: { $0.id == id }),
              let endpoint = TerminalManager.shared.agentEndpoint(for: sessions[index].focusedPaneId),
              endpoint.phase != .stopped else { return false }
        guard sessions[index].taskQueue.enqueue(prompt, forPane: endpoint.paneId) == nil else { return false }
        queueDeliveryPaused = false
        startNextQueuedTaskIfPossible(for: id)
        persistSessions()
        NotificationCenter.default.post(name: .NotchyNotchStatusChanged, object: nil)
        return true
    }

    func resumeTaskQueue() {
        guard !queuePersistenceUnavailable, !isTerminating else { return }
        queueDeliveryPaused = false
        for id in sessions.map(\.id) {
            startNextQueuedTaskIfPossible(for: id)
            if pendingAgentDelivery != nil { break }
        }
    }

    private func startNextQueuedTaskIfPossible(for sessionId: UUID) {
        guard !persistenceIsReadOnly, !isRestoringSessions, !isTerminating, !queueDeliveryPaused,
              pendingAgentDelivery == nil,
              let index = sessions.firstIndex(where: { $0.id == sessionId }),
              let paneId = sessions[index].taskQueue.tasks.first(where: { $0.state == .queued })?.paneId,
              let endpoint = TerminalManager.shared.agentEndpoint(for: paneId),
              let intent = sessions[index].prepareQueuedDelivery(to: endpoint) else { return }
        pendingAgentDelivery = intent
        let snapshot = SessionPersistence.Store(sessions: sessions.map(PersistedSession.init(from:)), activeSessionId: activeSessionId)
        // Enqueue synchronously on MainActor, before a newer snapshot can overtake this one.
        sessionFiles.saveDurably(snapshot) { [weak self] result in
            guard let self else { return }
            Task { @MainActor in self.finishQueuedDelivery(intent, result: result) }
        }
    }

    private func finishQueuedDelivery(_ intent: AgentQueueDeliveryIntent, result: Result<Void, Error>) {
        guard pendingAgentDelivery?.task.id == intent.task.id else { return }
        pendingAgentDelivery = nil
        let persisted: Bool
        switch result {
        case .success: persisted = true
        case .failure(let error):
            persisted = false
            queueDeliveryPaused = true
            recordFileAccessIssue(error, operation: .sessionStorage)
            logger.error("Agent delivery paused after session write failure: \(error.localizedDescription, privacy: .public)")
        }
        if let index = sessions.firstIndex(where: { $0.id == intent.sessionId }) {
            let endpoint = intent.task.paneId.flatMap { TerminalManager.shared.agentEndpoint(for: $0) }
            _ = sessions[index].finishQueuedDelivery(intent, persisted: persisted && !persistenceIsReadOnly && !isTerminating,
                                                     to: endpoint) { packet in
                guard let endpoint else { return false }
                return TerminalManager.shared.sendQueuedPrompt(to: endpoint.paneId, instanceId: endpoint.instanceId, packet: packet)
            }
        }
        persistSessions()
        if persisted {
            for id in sessions.map(\.id) {
                startNextQueuedTaskIfPossible(for: id)
                if pendingAgentDelivery != nil { break }
            }
        }
    }

    func updateAgentQueueState(_ paneId: UUID, instanceId: UUID, phase: AgentQueuePhase, completed: Bool) {
        guard TerminalManager.shared.managedAgentInstance(for: paneId) == instanceId,
              let index = sessions.firstIndex(where: { $0.splitRoot.allPaneIds.contains(paneId) }) else { return }
        agentQueuePhases[paneId] = phase
        if completed {
            _ = sessions[index].taskQueue.finishRunning(paneId: paneId, instanceId: instanceId)
        }
        if phase == .ready { startNextQueuedTaskIfPossible(for: sessions[index].id) }
        if completed || sessions[index].taskQueue.runningTask != nil { persistSessions() }
    }

    func agentDidStop(_ paneId: UUID, instanceId: UUID) {
        agentQueuePhases.removeValue(forKey: paneId)
        guard let index = sessions.firstIndex(where: { $0.splitRoot.allPaneIds.contains(paneId) }),
              let running = sessions[index].taskQueue.runningTask,
              running.paneId == paneId, running.agentInstanceId == instanceId else { return }
        _ = sessions[index].taskQueue.cancelRunning()
        persistSessions()
    }

    var canLaunchAgent: Bool {
        guard let paneId = activeSession?.focusedPaneId else { return false }
        if let phase = agentQueuePhases[paneId], phase != .ready && phase != .stopped { return false }
        return TerminalManager.shared.canReplaceWithAgent(paneId)
    }

    func launchAgent(command: String) {
        guard let index = sessions.firstIndex(where: { $0.id == activeSessionId }),
              let request = TerminalLaunchRequest.parse(command) else { return }
        let paneId = sessions[index].focusedPaneId
        let sessionId = sessions[index].id
        guard TerminalManager.shared.canReplaceWithAgent(paneId), confirmStopping([paneId]),
              let currentIndex = sessions.firstIndex(where: { $0.id == sessionId }),
              sessions[currentIndex].focusedPaneId == paneId,
              TerminalManager.shared.canReplaceWithAgent(paneId) else { return }
        TerminalManager.shared.setAgent(request, for: paneId)
        if sessions[currentIndex].conversationRefs[paneId] != nil {
            sessions[currentIndex].taskQueue.cancelTasks(forPane: paneId)
            sessions[currentIndex].forgetConversation(paneId)
            conversationErrors.removeValue(forKey: paneId)
            persistSessions()
        }
        sessions[currentIndex].generation += 1
    }

    func cancelActiveTask() {
        guard let id = activeSessionId,
              let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let running = sessions[index].taskQueue.runningTask
        let paneId = running?.paneId ?? sessions[index].focusedPaneId
        if running?.deliveryPhase != .preparing,
           let endpoint = TerminalManager.shared.agentEndpoint(for: paneId),
           endpoint.snapshot.processVerified, endpoint.snapshot.processRunning,
           running == nil || running?.agentInstanceId == endpoint.instanceId {
            TerminalManager.shared.cancelAgentOperation(to: paneId, instanceId: endpoint.instanceId)
        }
        _ = sessions[index].taskQueue.cancelRunning()
        persistSessions()
    }

    func copyLatestResult() {
        guard let summary = activeSession?.lastCompletedSummary,
              !summary.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(summary, forType: .string)
    }

    func openActiveProject() {
        guard let session = activeSession else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: session.projectPath ?? session.workingDirectory))
    }

    // MARK: - Session Persistence

    private func restoreSessions() async {
        let result = await sessionFiles.load()
        switch result {
        case .failure(let error):
            persistenceIsReadOnly = true
            recordFileAccessIssue(error, operation: .sessionStorage)
            logger.error("Session store preserved without modification: \(error.localizedDescription)")
        case .success(let loaded):
            queueRecoveryBackupURL = loaded?.queueRecoveryBackupURL
            guard let loaded, !loaded.sessions.isEmpty else { return }
            let requested = sessions
            let selected = activeSessionId
            var restored = loaded.sessions.map { TerminalSession(persisted: $0) }
            for index in restored.indices {
                restored[index].hasStarted = true
                restored[index].hasBeenSelected = true
            }
            sessions = restored + requested
            activeSessionId = selected ?? loaded.activeSessionId ?? sessions.first?.id
        }
    }

    func eraseRecoveryBackups() async throws {
        try await sessionFiles.eraseRecoveryBackups()
        queueRecoveryBackupURL = nil
    }

    func saveSessions(terminating: Bool = false) {
        if terminating { isTerminating = true }
        // Termination must drain I/O; ordinary UI saves only enqueue the snapshot.
        persistDebounceTask?.cancel()
        persistDebounceTask = nil
        persistNow()
        if terminating { sessionFiles.flushSync() }
    }

    /// Schedules a debounced persistence write. Multiple rapid mutations (drag
    /// reorder, working-directory updates, status churn) coalesce into one write.
    private func persistSessions() {
        persistDebounceTask?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.persistNow()
            }
        }
        persistDebounceTask = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.persistDebounceInterval, execute: work)
    }

    private func persistNow() {
        guard !persistenceIsReadOnly, !isRestoringSessions else { return }
        let snapshot = SessionPersistence.Store(sessions: sessions.map(PersistedSession.init(from:)), activeSessionId: activeSessionId)
        sessionFiles.save(snapshot) { [weak self] result in
            guard let self else { return }
            Task { @MainActor in
                switch result {
                case .failure(let error):
                    self.recordFileAccessIssue(error, operation: .sessionStorage)
                    logger.error("Failed to persist sessions: \(error.localizedDescription, privacy: .public)")
                case .success:
                    if !self.hasMigratedLegacyStore {
                        self.hasMigratedLegacyStore = true
                        UserDefaults.standard.removeObject(forKey: "persistedSessions")
                        UserDefaults.standard.removeObject(forKey: "activeSessionId")
                    }
                }
            }
        }
    }

    func updateWorkingDirectory(_ paneId: UUID, directory: String) {
        guard let index = sessionIndex(forPane: paneId) else { return }
        let oldDir = sessions[index].splitRoot.workingDirectory(for: paneId)
        guard oldDir != directory else { return }
        sessions[index].splitRoot = sessions[index].splitRoot.updatingWorkingDirectory(paneId, to: directory)
        if sessions[index].focusedPaneId == paneId {
            sessions[index].workingDirectory = directory
        }
        persistSessions()
    }

    /// Select a tab — auto-starts the terminal and clears taskCompleted indicators.
    /// If the tab is sleeping, selecting it wakes it (terminal will respawn).
    func selectSession(_ id: UUID) {
        activeSessionId = id
        unreadSessionIds.remove(id)
        if let index = sessions.firstIndex(where: { $0.id == id }) {
            if sessions[index].isSleeping {
                sessions[index].isSleeping = false
            }
            sessions[index].hasBeenSelected = true
            startSessionIfNeeded(id)

            // Clear taskCompleted status on all panes when user opens the tab
            for paneId in sessions[index].paneStatuses.keys {
                clearPaneNotification(paneId)
            }
            sessions[index].acknowledgeCompletions()
            NotificationCenter.default.post(name: .NotchyNotchStatusChanged, object: nil)

            // Expand terminal if collapsed when user taps a tab
            if !isTerminalExpanded {
                isTerminalExpanded = true
                NotificationCenter.default.post(name: .NotchyExpandPanel, object: nil)
            }
        }
        persistSessions()
    }

    /// Mark session as started (terminal will be created when view renders).
    /// If the session is sleeping, wake it on the same tick so a single user
    /// action (clicking the tab or the placeholder) is enough to respawn.
    func startSessionIfNeeded(_ id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        if sessions[index].isSleeping {
            sessions[index].isSleeping = false
        }
        if !sessions[index].hasStarted {
            sessions[index].hasStarted = true
        }
    }

    func moveSessionLeft(_ sessionId: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }), index > 0 else { return }
        sessions.swapAt(index, index - 1)
        persistSessions()
    }

    func moveSessionRight(_ sessionId: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }), index < sessions.count - 1 else { return }
        sessions.swapAt(index, index + 1)
        persistSessions()
    }

    /// "+" button: creates a plain terminal session with no project association
    func createQuickSession() {
        let session = TerminalSession(
            projectName: "Terminal",
            started: true
        )
        sessions.append(session)
        activeSessionId = session.id
        persistSessions()
    }

    func createAgentSession(command: String) {
        guard let request = TerminalLaunchRequest.parse(command) else { return }
        let dir = activeSession?.workingDirectory ?? NSHomeDirectory()
        let session = TerminalSession(
            projectName: request.provider.displayName,
            projectPath: activeSession?.projectPath,
            workingDirectory: dir,
            started: true,
            customCommand: command
        )
        sessions.append(session)
        activeSessionId = session.id
        persistSessions()
    }

    func resumeExternalConversation(_ reference: ExternalConversationReference) async -> String? {
        guard reference.isValid, !Task.isCancelled, !isTerminating, !isRestoringSessions else { return L10n.shared.conversationUnavailable }
        // If this exact local conversation already owns a live or starting pane, focus it.
        if let existing = sessions.first(where: { session in
            session.conversationRefs.contains { $0.value.sameConversation(as: reference) && session.authorizedConversationPanes.contains($0.key) }
        }), let pane = existing.conversationRefs.first(where: {
            $0.value.sameConversation(as: reference) && existing.authorizedConversationPanes.contains($0.key)
        })?.key {
            selectSession(existing.id)
            focusPane(pane)
            return nil
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let environment = ProcessInfo.processInfo.environment
        let roots = await Task.detached(priority: .utility) {
            ExternalSessionRoots(home: home, environment: environment)
        }.value
        do {
            guard try await externalSessions.verify(reference, roots: roots) else { return L10n.shared.conversationUnavailable }
        } catch { return L10n.shared.conversationUnavailable }
        let accessible = await Task.detached(priority: .utility) {
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: reference.directory, isDirectory: &directory) && directory.boolValue
        }.value
        guard !Task.isCancelled, !isTerminating else { return L10n.shared.conversationUnavailable }
        guard accessible else { return L10n.shared.conversationMissingDirectory }

        // Recheck after I/O so two simultaneous resume requests cannot start two PTYs.
        if let index = sessions.firstIndex(where: { $0.conversationRefs.values.contains(where: { $0.sameConversation(as: reference) }) }),
           let pane = sessions[index].conversationRefs.first(where: { $0.value.sameConversation(as: reference) })?.key {
            let id = sessions[index].id
            if !sessions[index].authorizedConversationPanes.contains(pane) {
                TerminalManager.shared.destroyTerminal(for: pane, forgetAgent: true)
                conversationErrors.removeValue(forKey: pane)
                sessions[index].authorizeConversation(reference, paneId: pane)
                sessions[index].generation += 1
            }
            selectSession(id)
            focusPane(pane)
        } else {
            let project = ShellSafety.sanitizeForDisplay((reference.directory as NSString).lastPathComponent)
            var session = TerminalSession(projectName: project.isEmpty ? reference.id.provider.displayName : project,
                                          projectPath: reference.directory, workingDirectory: reference.directory, started: true)
            session.authorizeConversation(reference, paneId: session.focusedPaneId)
            sessions.append(session)
            selectSession(session.id)
        }
        persistSessions()
        return nil
    }

    func conversationProcessTerminated(_ paneId: UUID, error: String? = nil) {
        guard let index = sessionIndex(forPane: paneId), sessions[index].conversationRefs[paneId] != nil else { return }
        conversationErrors[paneId] = error
        sessions[index].authorizedConversationPanes.remove(paneId)
        sessions[index].taskQueue.cancelTasks(forPane: paneId)
        sessions[index].generation += 1
        persistSessions()
    }

    /// Opens a new tab rooted at a directory (e.g. a folder dropped onto the
    /// panel). Treated as a project so the terminal auto-launches Claude when a
    /// CLAUDE.md is present, matching the normal project-open behavior.
    func createSession(forDirectory dir: String) {
        // A folder name is attacker-controllable (cloned repo, unzipped
        // archive) and flows into notifications, the tab strip and menus.
        // Strip bidi-override / zero-width / control codepoints so it can't
        // spoof that UI (Trojan-Source style).
        let name = ShellSafety.sanitizeForDisplay((dir as NSString).lastPathComponent)
        let session = TerminalSession(
            projectName: name.isEmpty ? "Terminal" : name,
            projectPath: dir,
            workingDirectory: dir,
            started: true
        )
        sessions.append(session)
        activeSessionId = session.id
        persistSessions()
    }

    /// Duplicates a tab including its full split layout: the pane tree is cloned
    /// with fresh pane ids (so each new pane spawns its own terminal) at the same
    /// working directories. Live terminal state is not copied. The copy is
    /// inserted right after the original and becomes active.
    func duplicateSession(_ id: UUID) {
        guard let src = sessions.first(where: { $0.id == id }) else { return }
        let clonedRoot = src.splitRoot.clonedWithFreshIds()
        var dup = TerminalSession(
            projectName: src.projectName,
            projectPath: src.projectPath,
            workingDirectory: src.workingDirectory,
            started: true,
            customCommand: src.customCommand
        )
        dup.splitRoot = clonedRoot
        dup.plainShellOnly = src.plainShellOnly
        dup.focusedPaneId = clonedRoot.allPaneIds.first ?? dup.focusedPaneId
        let insertAt = (sessions.firstIndex(where: { $0.id == id }) ?? sessions.count - 1) + 1
        sessions.insert(dup, at: insertAt)
        activeSessionId = dup.id
        persistSessions()
    }

    /// Opens a sibling tab running in a fresh git worktree of the given tab's
    /// repo, so another Claude can work the same project in parallel without
    /// touching the original working tree. No-op (logged) if it isn't a git repo.
    var busyWorktreeSessions: Set<UUID> = []

    func createWorktreeSession(from id: UUID) async {
        guard let source = sessions.first(where: { $0.id == id }), busyWorktreeSessions.insert(id).inserted else { return }
        defer { busyWorktreeSessions.remove(id) }
        let directory = source.projectPath ?? source.workingDirectory
        let name = source.projectName
        let result = await Task.detached(priority: .userInitiated) {
            Result { try WorktreeManager.shared.createWorktree(forRepoAt: directory, name: name) }
        }.value
        switch result {
        case .failure(let error):
            recordFileAccessIssue(error, operation: .worktree, directory: directory)
            logger.error("Worktree creation failed: \(error.localizedDescription, privacy: .public)")
        case .success(let handle):
            let session = TerminalSession(projectName: name, projectPath: handle.path, workingDirectory: handle.path,
                                          started: true, worktreeBranch: handle.branch, worktreeRepoRoot: handle.repoRoot)
            let insertAt = (sessions.firstIndex(where: { $0.id == id }) ?? sessions.count - 1) + 1
            sessions.insert(session, at: insertAt)
            activeSessionId = session.id
            persistSessions()
        }
    }

    func toggleNotifications(_ id: UUID) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[i].notificationsMuted.toggle()
        persistSessions()
    }

    func renameSession(_ id: UUID, to newName: String) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[index].projectName = ShellSafety.sanitizeForDisplay(newName)
        persistSessions()
    }

    /// Cache mapping pane id → owning session id. Self-healing: every hit is
    /// verified against the current split tree and any miss triggers a full
    /// rebuild, so split/close/restore mutations never need to invalidate it.
    /// Avoids a DFS over every session's split tree on each output event.
    @ObservationIgnored private var paneToSessionCache: [UUID: UUID] = [:]

    private func sessionIndex(forPane paneId: UUID) -> Int? {
        if let sid = paneToSessionCache[paneId],
           let index = sessions.firstIndex(where: { $0.id == sid }),
           sessions[index].splitRoot.containsPane(paneId) {
            return index
        }
        paneToSessionCache.removeAll(keepingCapacity: true)
        for session in sessions {
            for pane in session.splitRoot.allPaneIds {
                paneToSessionCache[pane] = session.id
            }
        }
        guard let sid = paneToSessionCache[paneId],
              let index = sessions.firstIndex(where: { $0.id == sid }) else { return nil }
        return index
    }

    /// Flag a session as having unread output when a chunk arrives on a pane
    /// whose tab is not active. Idempotent: only mutates on the first chunk
    /// after the flag was cleared, so a busy background tab won't churn.
    func noteOutput(forPane paneId: UUID) {
        guard let index = sessionIndex(forPane: paneId) else { return }
        let sessionId = sessions[index].id
        guard sessionId != activeSessionId, !sessions[index].isSleeping else { return }
        guard !unreadSessionIds.contains(sessionId) else { return }
        unreadSessionIds.insert(sessionId)
    }

    func updateTerminalOwner(_ paneId: UUID, owner: TerminalOwner) {
        guard let index = sessionIndex(forPane: paneId), !sessions[index].isSleeping,
              sessions[index].paneOwners[paneId]?.sharesStatusIdentity(with: owner) != true else { return }
        // A process replacement is not an agent completing its turn.
        terminalDidExit(paneId)
        sessions[index].paneOwners[paneId] = owner
        sessions[index].paneStatusChangedAt[paneId] = Date()
    }

    func terminalDidExit(_ paneId: UUID) {
        clearImageAttachment(paneId)
        clearPaneNotification(paneId)
        completionTransitionTasks.removeValue(forKey: paneId)?.cancel()
        paneCompletionInfo.removeValue(forKey: paneId)
        guard let index = sessionIndex(forPane: paneId) else { return }
        sessions[index].clearPaneActivity(paneId)
        updateSleepPrevention()
        NotificationCenter.default.post(name: .NotchyNotchStatusChanged, object: nil)
    }

    func updateTerminalStatus(_ paneId: UUID, status: TerminalStatus) {
        guard let index = sessionIndex(forPane: paneId) else { return }
        // A sleeping session has no live terminals; any in-flight status callback
        // from a torn-down terminal must not resurrect paneStatuses.
        guard !sessions[index].isSleeping else { return }

        let oldPaneStatus = sessions[index].paneStatuses[paneId] ?? .idle
        guard oldPaneStatus != status else { return }

        if oldPaneStatus == .taskCompleted && status == .idle { return }

        let previousAggregate = sessions[index].terminalStatus
        sessions[index].paneStatuses[paneId] = status
        sessions[index].paneStatusChangedAt[paneId] = Date()
        if status == .working || status == .waitingForInput { sessions[index].paneLastEvent.removeValue(forKey: paneId) }
        let newAggregate = sessions[index].terminalStatus
        let sessionId = sessions[index].id

        updateSleepPrevention()

        if status == .working && oldPaneStatus != .working {
            sessions[index].paneWorkingStartedAt[paneId] = Date()
        }

        clearPaneNotification(paneId)
        let sessionName = sessions[index].projectName
        if status == .waitingForInput {
            playSound(named: "waitingForInput")
            sendNotification(title: L10n.shared.actionRequired, body: L10n.shared.needsInput(sessionName), sessionId: sessionId, paneId: paneId)
            if isPinned && !isTerminalExpanded && sessionId == activeSessionId {
                isTerminalExpanded = true
                NotificationCenter.default.post(name: .NotchyExpandPanel, object: nil)
            }
        } else if status == .taskCompleted {
            let info = paneCompletionInfo[paneId]
            let hadError = info?.hadError ?? false
            let title = hadError ? L10n.shared.taskFailed : L10n.shared.taskCompleted
            let body = (info?.summary).map { "\(sessionName): \($0)" }
                ?? L10n.shared.sessionFinished(sessionName)
            playSound(named: "taskCompleted")
            sendNotification(title: title, body: body, sessionId: sessionId, paneId: paneId)
            sessions[index].lastCompletedSummary = info?.summary
            sessions[index].paneLastEvent[paneId] = (info?.summary).map { ShellSafety.sanitizeForDisplay(String($0.prefix(160))) }
            paneCompletionInfo.removeValue(forKey: paneId)
            persistSessions()
        }
        if newAggregate != previousAggregate {
            NotificationCenter.default.post(name: .NotchyNotchStatusChanged, object: nil)
        }

        // Per-pane working→idle delay for taskCompleted. Skip trivial tasks,
        // but measure the ACTUAL working duration (idle moment − start) now —
        // the old check read `now − start` inside the delayed task, so the 3 s
        // confirmation sleep inflated it and suppressed real short tasks.
        if status == .idle && oldPaneStatus == .working {
            let sessionId = sessions[index].id
            let workDuration = sessions[index].paneWorkingStartedAt[paneId].map { Date().timeIntervalSince($0) }
            scheduleTaskCompletionConfirmation(paneId: paneId, sessionId: sessionId, workDuration: workDuration)
        }
    }

    /// Pure gate for firing a "task completed" after the confirmation window:
    /// the pane must still be idle and the work must not have been trivial.
    private func scheduleTaskCompletionConfirmation(paneId: UUID, sessionId: UUID, workDuration: TimeInterval?) {
        completionTransitionTasks[paneId]?.cancel()
        completionTransitionTasks[paneId] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.confirmationDelay)
            guard !Task.isCancelled else { return }
            guard let self,
                  let index = self.sessions.firstIndex(where: { $0.id == sessionId }) else { return }
            let paneStatus = self.sessions[index].paneStatuses[paneId]
            guard TaskCompletionGate.shouldConfirm(
                currentPaneStatus: paneStatus,
                workDuration: workDuration,
                minimumWorkDuration: Self.minTaskWorkDuration
            ) else { return }
            self.completionTransitionTasks[paneId] = nil
            self.updateTerminalStatus(paneId, status: .taskCompleted)
        }
    }

    /// Cancels any pending completion confirmation for every pane of a
    /// session that is being closed, slept or restarted.
    private func cancelCompletionTransitions(forSession id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        for paneId in sessions[index].splitRoot.allPaneIds {
            completionTransitionTasks[paneId]?.cancel()
            completionTransitionTasks.removeValue(forKey: paneId)
        }
    }

    private func playSound(named name: String) {
        let now = Date()
        guard now.timeIntervalSince(lastSoundPlayedAt) >= 1.0 else { return }
        guard let url = Bundle.main.url(forResource: name, withExtension: "mp3") else { return }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            activePlayers.removeAll { !$0.isPlaying }
            activePlayers.append(player)
            player.play()
            lastSoundPlayedAt = now
        } catch {
            logger.error("Failed to play sound '\(name)': \(error.localizedDescription)")
        }
    }

    private func updateSleepPrevention() {
        let anyWorking = sessions.contains { $0.terminalStatus == .working }
        if anyWorking && sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
                reason: "Agent CLI working"
            )
        } else if !anyWorking, let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
    }

    /// Close tab: removes the session entirely
    /// Refresh the lastCheckpoint for the active session
    func refreshLastCheckpoint() {
        let refreshID = UUID()
        checkpointRefreshID = refreshID
        guard let session = activeSession,
              let dir = session.checkpointDirectory else {
            lastCheckpoint = nil
            lastCheckpointProjectName = nil
            lastCheckpointProjectDir = nil
            return
        }
        let projectDir = dir
        let projectName = session.projectName
        let sessionId = session.id
        if lastCheckpointProjectDir != projectDir || lastCheckpointProjectName != projectName {
            lastCheckpoint = nil
            lastCheckpointProjectDir = nil
            lastCheckpointProjectName = nil
        }
        // `checkpoints` runs `git for-each-ref` synchronously. This lookup
        // runs on every tab switch and every panel open, so
        // on main it stalls the UI for as long as git takes on that repo.
        Task.detached(priority: .userInitiated) {
            let latest = CheckpointManager.shared.checkpoints(for: projectName, in: projectDir).first
            await MainActor.run {
                let store = SessionStore.shared
                // The user may have switched tabs while git ran — a late result
                // for the previous tab must not overwrite the current one.
                guard store.checkpointRefreshID == refreshID, store.activeSessionId == sessionId,
                      store.activeSession?.checkpointDirectory == projectDir,
                      store.activeSession?.projectName == projectName else { return }
                store.lastCheckpoint = latest
                store.lastCheckpointProjectName = projectName
                store.lastCheckpointProjectDir = projectDir
            }
        }
    }

    /// Restore the most recent checkpoint for the active session
    func restoreLastCheckpoint() {
        guard let checkpoint = lastCheckpoint,
              let projectDir = lastCheckpointProjectDir else { return }
        checkpointStatus = "Restoring checkpoint…"
        Task.detached(priority: .userInitiated) {
            do {
                try CheckpointManager.shared.restoreCheckpoint(checkpoint, to: projectDir)
            } catch {
                await MainActor.run { SessionStore.shared.recordFileAccessIssue(error, operation: .checkpoint, directory: projectDir) }
                logger.error("Failed to restore checkpoint: \(error.localizedDescription)")
            }
            await MainActor.run {
                SessionStore.shared.checkpointStatus = nil
                SessionStore.shared.lastCheckpoint = nil
            }
        }
    }

    /// Create a checkpoint with progress status
    func createCheckpointForActiveSession() {
        guard let session = activeSession,
              let dir = session.checkpointDirectory else { return }
        let projectDir = dir
        let projectName = session.projectName
        checkpointStatus = "Saving checkpoint…"
        Task.detached(priority: .userInitiated) {
            do {
                try CheckpointManager.shared.createCheckpoint(projectName: projectName, projectDirectory: projectDir)
            } catch {
                await MainActor.run { SessionStore.shared.recordFileAccessIssue(error, operation: .checkpoint, directory: projectDir) }
                logger.error("Failed to create checkpoint: \(error.localizedDescription)")
            }
            await MainActor.run {
                SessionStore.shared.refreshLastCheckpoint()
                SessionStore.shared.checkpointStatus = nil
            }
        }
    }

    /// Create a checkpoint for a specific session by ID
    func createCheckpoint(for sessionId: UUID) {
        guard let session = sessions.first(where: { $0.id == sessionId }),
              let dir = session.checkpointDirectory else { return }
        let projectDir = dir
        let projectName = session.projectName
        checkpointStatus = "Saving checkpoint…"
        Task.detached(priority: .userInitiated) {
            do {
                try CheckpointManager.shared.createCheckpoint(projectName: projectName, projectDirectory: projectDir)
            } catch {
                await MainActor.run { SessionStore.shared.recordFileAccessIssue(error, operation: .checkpoint, directory: projectDir) }
                logger.error("Failed to create checkpoint for \(projectName): \(error.localizedDescription)")
            }
            await MainActor.run {
                SessionStore.shared.refreshLastCheckpoint()
                SessionStore.shared.checkpointStatus = nil
            }
        }
    }

    /// Sessions that have a project path (eligible for checkpoints)
    var checkpointEligibleSessions: [TerminalSession] {
        sessions.filter { $0.projectPath != nil }
    }

    /// Restore a specific checkpoint for a session
    func restoreCheckpoint(_ checkpoint: Checkpoint, for sessionId: UUID) {
        guard let session = sessions.first(where: { $0.id == sessionId }),
              let dir = session.checkpointDirectory else { return }
        let projectDir = dir
        checkpointStatus = "Restoring checkpoint…"
        Task.detached(priority: .userInitiated) {
            do {
                try CheckpointManager.shared.restoreCheckpoint(checkpoint, to: projectDir)
            } catch {
                await MainActor.run { SessionStore.shared.recordFileAccessIssue(error, operation: .checkpoint, directory: projectDir) }
                logger.error("Failed to restore checkpoint: \(error.localizedDescription)")
            }
            await MainActor.run {
                SessionStore.shared.checkpointStatus = nil
                SessionStore.shared.refreshLastCheckpoint()
            }
        }
    }

    private var confirmingProcessStop = false

    private func processStopNotice(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.shared.processStopTitle
        alert.informativeText = message
        alert.runModal()
    }

    func confirmStopping(_ paneIds: [UUID]) -> Bool {
        guard !confirmingProcessStop else { return false }
        confirmingProcessStop = true
        setDialogVisible(true, owner: "process-stop")
        defer {
            confirmingProcessStop = false
            setDialogVisible(false, owner: "process-stop")
        }
        let targets = paneIds.map { TerminalManager.shared.stopTarget(for: $0) }
        guard !targets.contains(where: { $0.activity == .unknown }) else {
            processStopNotice(L10n.shared.processStopUnknown)
            return false
        }
        let running = targets.filter { $0.activity.requiresConfirmation }
        guard !running.isEmpty else { return true }
        let labels = running.map { target in
            let name = sessionIndex(forPane: target.paneId).map { sessions[$0].projectName } ?? ""
            if case .running(let processes) = target.activity {
                return "\(ShellSafety.sanitizeForDisplay(name)): \(processes.map { ShellSafety.sanitizeForDisplay($0.label) }.joined(separator: ", "))"
            }
            return ShellSafety.sanitizeForDisplay(name)
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.shared.processStopTitle
        alert.informativeText = ([L10n.shared.processStopMessage] + labels).joined(separator: "\n")
        alert.addButton(withTitle: L10n.shared.cancel)
        alert.addButton(withTitle: L10n.shared.stopProcesses)
        guard alert.runModal() == .alertSecondButtonReturn else { return false }
        let current = paneIds.map { TerminalManager.shared.stopTarget(for: $0) }
        guard TerminalStopTarget.permitsStop(confirmed: targets, current: current, userApproved: true) else {
            processStopNotice(L10n.shared.processStopChanged)
            return false
        }
        return true
    }

    func confirmQuitting() -> Bool {
        let panes = sessions.flatMap { $0.splitRoot.allPaneIds }
        return confirmStopping(panes) && panes == sessions.flatMap { $0.splitRoot.allPaneIds }
    }

    func restartSession(_ id: UUID) {
        guard let session = sessions.first(where: { $0.id == id }),
              confirmStopping(session.splitRoot.allPaneIds),
              let index = sessions.firstIndex(where: { $0.id == id }),
              sessions[index].splitRoot.allPaneIds == session.splitRoot.allPaneIds else { return }
        cancelCompletionTransitions(forSession: id)
        for paneId in sessions[index].splitRoot.allPaneIds {
            TerminalManager.shared.destroyTerminal(for: paneId)
        }
        sessions[index].authorizedConversationPanes.removeAll()
        sessions[index].paneStatuses.removeAll()
        sessions[index].paneOwners.removeAll()
        sessions[index].paneWorkingStartedAt.removeAll()
        sessions[index].paneStatusChangedAt.removeAll()
        sessions[index].paneLastEvent.removeAll()
        sessions[index].generation += 1
        updateSleepPrevention()
    }

    /// Puts a session to sleep: kills all of its pane shells, frees the terminal
    /// views, and marks the session as sleeping. The pane tree and working
    /// directories are preserved so `wakeSession` can spawn fresh shells in the
    /// same layout. While sleeping, the session contributes no aggregate status.
    func sleepSession(_ id: UUID) {
        guard let session = sessions.first(where: { $0.id == id }), !session.isSleeping,
              confirmStopping(session.splitRoot.allPaneIds),
              sessions.first(where: { $0.id == id })?.splitRoot.allPaneIds == session.splitRoot.allPaneIds else { return }
        sleepConfirmedSession(id)
    }

    private func sleepConfirmedSession(_ id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }),
              !sessions[index].isSleeping else { return }

        cancelCompletionTransitions(forSession: id)
        for paneId in sessions[index].splitRoot.allPaneIds {
            TerminalManager.shared.destroyTerminal(for: paneId)
        }
        sessions[index].authorizedConversationPanes.removeAll()
        sessions[index].paneStatuses.removeAll()
        sessions[index].paneOwners.removeAll()
        sessions[index].paneWorkingStartedAt.removeAll()
        sessions[index].paneStatusChangedAt.removeAll()
        sessions[index].paneLastEvent.removeAll()
        sessions[index].isSleeping = true
        // hasStarted=false forces TerminalSessionView to re-spawn on next render.
        sessions[index].hasStarted = false
        sessions[index].generation += 1

        // If the active tab was just put to sleep, fall through to a non-sleeping
        // sibling so the panel doesn't show an empty area waiting for a render.
        if activeSessionId == id, let next = sessions.first(where: { !$0.isSleeping && $0.id != id }) {
            activeSessionId = next.id
        }

        updateSleepPrevention()
        NotificationCenter.default.post(name: .NotchyNotchStatusChanged, object: nil)
        persistSessions()
    }

    /// Wakes a sleeping session. The terminal will spawn lazily when the session
    /// becomes active and the SwiftUI view renders.
    func wakeSession(_ id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }),
              sessions[index].isSleeping else { return }
        sessions[index].isSleeping = false
        // Don't auto-set hasStarted here — let the selection path do it so the
        // terminal view actually mounts on the same runloop tick.
        NotificationCenter.default.post(name: .NotchyNotchStatusChanged, object: nil)
        persistSessions()
    }

    func toggleSleep(_ id: UUID) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        if session.isSleeping {
            wakeSession(id)
            selectSession(id)
        } else {
            sleepSession(id)
        }
    }

    /// Sleeps every non-sleeping session except the active one (or `keepId`).
    /// One-shot way to free resources when many tabs accumulated.
    func sleepInactiveTabs(except keepId: UUID? = nil) {
        let preserve = keepId ?? activeSessionId
        let candidates = sessions.filter { !$0.isSleeping && $0.id != preserve }
        let panes = candidates.flatMap { $0.splitRoot.allPaneIds }
        guard confirmStopping(panes),
              sessions.filter({ !$0.isSleeping && $0.id != preserve }).map(\.id) == candidates.map(\.id),
              sessions.filter({ !$0.isSleeping && $0.id != preserve }).flatMap({ $0.splitRoot.allPaneIds }) == panes else { return }
        for session in candidates { sleepConfirmedSession(session.id) }
    }

    /// Wakes every sleeping session. Used when the user wants to see all tabs
    /// live again.
    func wakeAllTabs() {
        for session in sessions where session.isSleeping {
            wakeSession(session.id)
        }
    }

    var sleepingTabCount: Int {
        sessions.filter { $0.isSleeping }.count
    }

    /// Closes a tab. When `discardWorktree` is true and the tab is a worktree,
    /// its git worktree and branch are deleted; otherwise they're left on disk.
    func closeSession(_ id: UUID, discardWorktree: Bool = false, recordClosedTab: Bool = true) {
        guard !busyWorktreeSessions.contains(id),
              let session = sessions.first(where: { $0.id == id }) else { return }
        if discardWorktree {
            guard !session.splitRoot.allPaneIds.contains(where: { TerminalManager.shared.stopTarget(for: $0).activity.requiresConfirmation }) else {
                processStopNotice(L10n.shared.processStopWorktree)
                return
            }
            guard let handle = sessions.first(where: { $0.id == id })?.worktreeHandle else { return }
            busyWorktreeSessions.insert(id)
            Task {
                let result = await Task.detached(priority: .userInitiated) {
                    Result { try WorktreeManager.shared.discardWorktree(handle) }
                }.value
                busyWorktreeSessions.remove(id)
                switch result {
                case .failure(let error):
                    recordFileAccessIssue(error, operation: .worktree, directory: handle.path)
                    logger.error("Worktree discard aborted; session retained: \(error.localizedDescription)")
                case .success:
                    guard sessions.first(where: { $0.id == id })?.worktreeHandle == handle else { return }
                    closeSession(id, recordClosedTab: false)
                }
            }
            return
        }
        guard confirmStopping(session.splitRoot.allPaneIds),
              sessions.first(where: { $0.id == id })?.splitRoot.allPaneIds == session.splitRoot.allPaneIds else { return }
        cancelCompletionTransitions(forSession: id)
        dropDialogOwners(forSession: id)
        if let session = sessions.first(where: { $0.id == id }) {
            if recordClosedTab { closedTabs.push(session) }
            for paneId in session.splitRoot.allPaneIds {
                TerminalManager.shared.destroyTerminal(for: paneId, forgetAgent: true)
                conversationErrors.removeValue(forKey: paneId)
                SessionHistoryManager.shared.deleteHistory(for: paneId)
            }
        }
        SessionHistoryManager.shared.deleteHistory(for: id)
        sessions.removeAll { $0.id == id }
        if activeSessionId == id {
            activeSessionId = sessions.first?.id
        }
        updateSleepPrevention()
        persistSessions()
    }

    func reopenClosedTab() {
        guard let session = closedTabs.pop() else { return }
        sessions.append(session)
        selectSession(session.id)
    }

    // MARK: - Split Pane Operations

    func updateSplitRatio(_ splitId: UUID, ratio: CGFloat) {
        guard let index = sessions.firstIndex(where: { $0.splitRoot.containsPane(splitId) || $0.splitRoot.id == splitId }) else { return }
        let clamped = max(0.2, min(0.8, ratio))
        sessions[index].splitRoot = sessions[index].splitRoot.updatingRatio(splitId, to: clamped)
    }

    func persistSplitRatio() {
        persistSessions()
    }

    func splitFocusedPane(direction: SplitDirection, placeNewBefore: Bool = false) {
        guard let index = sessions.firstIndex(where: { $0.id == activeSessionId }) else { return }
        let paneId = sessions[index].focusedPaneId
        let (newRoot, newPaneId) = sessions[index].splitRoot.splitting(
            paneId, direction: direction, placeNewBefore: placeNewBefore
        )
        sessions[index].splitRoot = newRoot
        sessions[index].focusedPaneId = newPaneId
        persistSessions()
    }

    func closeFocusedPane() {
        guard let session = activeSession else { return }
        let paneId = session.focusedPaneId
        guard session.splitRoot.allPaneIds.count > 1 else { closeSession(session.id); return }
        guard confirmStopping([paneId]),
              let index = sessions.firstIndex(where: { $0.id == session.id }),
              sessions[index].splitRoot.allPaneIds == session.splitRoot.allPaneIds,
              let newRoot = sessions[index].splitRoot.removing(paneId) else { return }

        completionTransitionTasks.removeValue(forKey: paneId)?.cancel()
        sessions[index].taskQueue.cancelTasks(forPane: paneId)
        TerminalManager.shared.destroyTerminal(for: paneId, forgetAgent: true)
        sessions[index].clearPaneActivity(paneId)
        sessions[index].forgetConversation(paneId)
        conversationErrors.removeValue(forKey: paneId)
        sessions[index].splitRoot = newRoot
        sessions[index].focusedPaneId = newRoot.allPaneIds.first ?? sessions[index].focusedPaneId
        startNextQueuedTaskIfPossible(for: sessions[index].id)
        updateSleepPrevention()
        persistSessions()
    }

    func openQuotaCenter() {
        showQuotaCenter = true
        setDialogVisible(true, owner: "quota-center")
        NotificationCenter.default.post(name: .NotchyShowPanel, object: nil)
    }

    func closeQuotaCenter() {
        showQuotaCenter = false
        setDialogVisible(false, owner: "quota-center")
    }

    func openAttentionCenter() {
        showAttentionCenter = true
        setDialogVisible(true, owner: "attention-center")
        NotificationCenter.default.post(name: .NotchyShowPanel, object: nil)
    }

    func closeAttentionCenter() {
        showAttentionCenter = false
        setDialogVisible(false, owner: "attention-center")
    }

    func visitAttentionEntry(_ entry: AgentAttentionEntry) {
        guard let session = sessions.first(where: { $0.id == entry.sessionId }),
              !session.isSleeping, session.splitRoot.containsPane(entry.id) else { return }
        selectSession(entry.sessionId)
        focusPane(entry.id)
        closeAttentionCenter()
    }

    func focusPane(_ paneId: UUID) {
        guard let index = sessionIndex(forPane: paneId) else { return }
        sessions[index].focusedPaneId = paneId
        TerminalManager.shared.focusTerminal(for: paneId)
    }

    func focusNextPane() {
        guard let index = sessions.firstIndex(where: { $0.id == activeSessionId }) else { return }
        if let next = sessions[index].splitRoot.nextPaneId(after: sessions[index].focusedPaneId) {
            sessions[index].focusedPaneId = next
            TerminalManager.shared.focusTerminal(for: next)
        }
    }

    func focusPreviousPane() {
        guard let index = sessions.firstIndex(where: { $0.id == activeSessionId }) else { return }
        if let prev = sessions[index].splitRoot.previousPaneId(before: sessions[index].focusedPaneId) {
            sessions[index].focusedPaneId = prev
            TerminalManager.shared.focusTerminal(for: prev)
        }
    }
}
