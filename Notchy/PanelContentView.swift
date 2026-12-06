import SwiftUI
import AppKit

/// A transparent view that initiates window dragging on mouseDown
/// and triggers a callback on double-click.
/// Place this behind interactive controls so it only catches clicks on empty space.
struct WindowDragArea: NSViewRepresentable {
    var onDoubleClick: (() -> Void)?

    func makeNSView(context: Context) -> DragAreaView {
        let view = DragAreaView()
        view.onDoubleClick = onDoubleClick
        return view
    }

    func updateNSView(_ nsView: DragAreaView, context: Context) {
        nsView.onDoubleClick = onDoubleClick
    }

    class DragAreaView: NSView {
        var onDoubleClick: (() -> Void)?

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                onDoubleClick?()
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}

/// Frosted-glass blur of whatever is behind the panel window, used under the
/// theme tint while the transparency setting is active. Intensity fades the
/// effect view itself — the system blur radius isn't public API.
private struct PanelBlurBackground: NSViewRepresentable {
    var intensity: Double
    var isDark: Bool

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        apply(to: view)
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        apply(to: view)
    }

    private func apply(to view: NSVisualEffectView) {
        view.alphaValue = intensity
        // Pin the material to the theme's appearance; left alone it follows
        // the system appearance and a dark theme washes out milky gray in
        // light mode.
        view.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
    }
}

struct PanelContentView: View {
    @Bindable var sessionStore: SessionStore
    var onClose: () -> Void
    var onToggleExpand: (() -> Void)?
    @State private var showRestoreConfirmation = false
    @State private var showAgentMenu = false
    @State private var showConversations = false
    @State private var showResources = false
    @State private var resourceDirectory = ""
    @State private var showGitReview = false
    @State private var gitReviewDirectory = ""
    @State private var selectedProvider: AgentProvider = .claude
    @State private var availableProviders: Set<AgentProvider>?
    @State private var modelCatalog: [AgentProvider: [AgentModelCatalogEntry]] = [:]
    @State private var loadingModelCatalog: Set<AgentProvider> = []
    @State private var modelPreferences = AgentModelPreference.load(from: UserDefaults.standard.data(forKey: AgentModelPreference.defaultsKey))
    @State private var showTaskQueue = false
    @State private var queuedTaskDraft = ""
    @State private var claudeUseChrome = false
    @State private var claudeSkipPermissions = false
    @State private var selectedThemeId = TerminalManager.shared.currentThemeId
    @State private var showSettings = false
    @State private var showPrivacySettings = false
    @State private var currentFontSize = TerminalManager.shared.fontSize
    @State private var currentFontName: String? = TerminalManager.shared.fontName
    @State private var availableMonoFonts: [String] = []
    @State private var isDropTargeted = false
    @State private var useGPURenderer = TerminalManager.shared.useGPURenderer
    @AppStorage(ProjectAgentPreference.defaultsKey) private var preferredProjectAgent = "automatic"
    @AppStorage(AppDelegate.globalHotkeyEnabledKey) private var globalHotkeyEnabled = true
    /// Refreshed each time the settings popover opens; drives the inline
    /// Input Monitoring hint under the hotkey toggle.
    @State private var hotkeyListenAccessGranted = true

    private var theme: TerminalTheme { sessionStore.currentTheme }

    /// Opens a tab for the first dropped folder (a dropped file resolves to its
    /// enclosing directory). Ignores anything that isn't a local path.
    private func handleFolderDrop(_ urls: [URL]) -> Bool {
        let localURLs = urls.filter(\.isFileURL)
        guard !localURLs.isEmpty else { return false }
        Task {
            let directory = await Task.detached(priority: .utility) { () -> String? in
                for url in localURLs {
                    var isDirectory: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
                    return isDirectory.boolValue ? url.path : url.deletingLastPathComponent().path
                }
                return nil
            }.value
            if let directory { sessionStore.createSession(forDirectory: directory) }
        }
        return true
    }

    /// Any overlay/dialog that must keep the panel from auto-hiding on
    /// resign-key (reported into SessionStore's dialog registry).
    private static let dialogOwner = "panelContent"

    private var anyDialogVisible: Bool {
        showRestoreConfirmation || showAgentMenu || showTaskQueue || showSettings
            || showPrivacySettings || showConversations || showGitReview || showResources || sessionStore.showAttentionCenter || sessionStore.showQuotaCenter || sessionStore.showCommandPalette || sessionStore.filePreview != nil
    }

    private var foregroundOpacity: Double {
        sessionStore.isWindowFocused ? 1.0 : 0.6
    }

    /// When expanded + unfocused, make chrome backgrounds semi-transparent.
    /// Scaled by the layered share of the user's opacity setting — the
    /// terminal cell fills contribute the other layer, so tint × fills
    /// composes to exactly the requested opacity over the terminal area
    /// (see TerminalManager.layeredPanelAlpha).
    private var chromeBackgroundOpacity: Double {
        let base = (!sessionStore.isWindowFocused && sessionStore.isTerminalExpanded) ? 0.5 : 1.0
        return base * (1 - (1 - sessionStore.panelOpacity).squareRoot())
    }

    /// Perceived luminance of the theme background — drives the blur's
    /// appearance so a dark theme gets the dark frosted material even when
    /// the system is in light mode (otherwise it washes out milky gray).
    private var themeIsDark: Bool {
        guard let rgb = theme.background.usingColorSpace(.deviceRGB) else { return true }
        let luminance = 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
        return luminance < 0.5
    }

    // Broken out of `body` — the monolithic expression exceeded the Release
    // type-checker's budget ("unable to type-check in reasonable time").
    private var topBar: some View {
        HStack(spacing: DS.Spacing.sm) {

            HStack(spacing: DS.Spacing.xxs) {
                Button(action: { showSettings.toggle() }) {
                    NotchyIcon(kind: .gear)
                        .dsChromeButton(isActive: showSettings)
                }
                .buttonStyle(.plain)
                .foregroundStyle(DS.Color.textPrimary.opacity(showSettings ? 1.0 : foregroundOpacity))
                .help(L10n.shared.settings)
                .accessibilityLabel(L10n.shared.settings)
                .popover(isPresented: $showSettings, arrowEdge: .bottom) {
                    settingsMenuContent
                }
            }

            WindowDragArea(onDoubleClick: {
                sessionStore.isTerminalExpanded.toggle()
                onToggleExpand?()
            })
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .overlay(alignment: .center) {
                // Centered + hugging while tabs fit; falls back to a
                // horizontal scroller once they'd overflow so they never
                // paint over the side control clusters.
                ViewThatFits(in: .horizontal) {
                    SessionTabBar(sessionStore: sessionStore)
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            SessionTabBar(sessionStore: sessionStore)
                        }
                        .task(id: sessionStore.activeSessionId) {
                            guard let selected = sessionStore.activeSessionId else { return }
                            // The new tab may be inserted on the same render.
                            await Task.yield()
                            guard !Task.isCancelled, sessionStore.activeSessionId == selected else { return }
                            proxy.scrollTo(selected, anchor: .center)
                        }
                    }
                }
                .allowsHitTesting(true)
            }

            HStack(spacing: DS.Spacing.xxs) {
                Button(action: { showAgentMenu.toggle() }) {
                    Group {
                        if selectedProvider == .claude { ClaudeIconView() }
                        else { Image(systemName: "sparkles").font(.system(size: 12, weight: .semibold)) }
                    }
                    .frame(width: 14, height: 14)
                    .dsChromeButton(isActive: showAgentMenu)
                }
                .buttonStyle(.plain)
                .help(L10n.shared.launchAgent)
                .accessibilityLabel(L10n.shared.launchAgent)
                .popover(isPresented: $showAgentMenu, arrowEdge: .bottom) {
                    agentMenuContent
                }

                if queuePresentation.showsButton {
                    Button(action: { showTaskQueue.toggle() }) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "list.bullet")
                                .font(.system(size: 11, weight: .semibold))
                                .frame(width: 14, height: 14)
                            if let count = sessionStore.activeSession?.taskQueue.pendingCount, count > 0 {
                                Text("\(count)")
                                    .font(.system(size: 8, weight: .bold))
                                    .padding(2)
                                    .background(Circle().fill(DS.Color.accent))
                                    .offset(x: 5, y: -5)
                            }
                        }
                        .dsChromeButton(isActive: showTaskQueue)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.shared.queueTitle)
                    .accessibilityLabel(L10n.shared.queueTitle)
                    .popover(isPresented: $showTaskQueue, arrowEdge: .bottom) {
                        taskQueueContent
                    }
                }

                Button(action: { sessionStore.createQuickSession() }) {
                    NotchyIcon(kind: .plus)
                        .dsChromeButton()
                }
                .buttonStyle(.plain)
                .foregroundStyle(DS.Color.textPrimary.opacity(foregroundOpacity))
                .help(L10n.shared.newTerminal)
                .accessibilityLabel(L10n.shared.newTerminal)
                .contextMenu {
                    Button(L10n.shared.reopenClosedTab) { sessionStore.reopenClosedTab() }
                        .disabled(!sessionStore.canReopenClosedTab)
                }
            }
        }
        .padding(.horizontal, DS.Spacing.sm)
        .padding(.vertical, DS.Spacing.xs)
        .background(DS.Color.bgElevated.opacity(chromeBackgroundOpacity))
        // Subtle gradient transition into the terminal area instead of a
        // hard 1px Divider.
        .overlay(alignment: .bottom) {
            LinearGradient(
                colors: [DS.Color.borderSubtle, .clear],
                startPoint: .top, endPoint: .bottom
            )
            .frame(height: 6)
            .offset(y: 6)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var checkpointBar: some View {
        if sessionStore.isTerminalExpanded, sessionStore.checkpointStatus != nil || sessionStore.lastCheckpoint != nil {
            HStack(spacing: DS.Spacing.sm) {
                if let status = sessionStore.checkpointStatus {
                    NotchyIcon(kind: .working, size: 10)
                        .foregroundStyle(DS.Color.accent)
                    Text(status)
                        .font(DS.Font.bodyMedium)
                        .foregroundStyle(DS.Color.textPrimary)
                    Spacer()
                } else if let checkpoint = sessionStore.lastCheckpoint {
                    NotchyIcon(kind: .bookmark, size: 11)
                        .foregroundStyle(DS.Color.accent)
                    Text(L10n.shared.checkpointSaved)
                        .font(DS.Font.bodyMedium)
                        .foregroundStyle(DS.Color.textPrimary)
                    Text(checkpoint.displayName)
                        .font(DS.Font.caption)
                        .foregroundStyle(DS.Color.textTertiary)

                    Spacer()

                    Button {
                        showRestoreConfirmation = true
                    } label: {
                        HStack(spacing: DS.Spacing.xs) {
                            NotchyIcon(kind: .restore, size: 11)
                            Text(L10n.shared.restoreLastCheckpoint)
                                .font(DS.Font.caption)
                        }
                        .padding(.horizontal, DS.Spacing.sm)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                                .fill(DS.Color.accentSoft)
                        )
                        .foregroundStyle(DS.Color.accent)
                    }
                    .buttonStyle(.plain)

                    Button(action: { sessionStore.lastCheckpoint = nil }) {
                        NotchyIcon(kind: .close, size: 10)
                            .foregroundStyle(DS.Color.textTertiary)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, DS.Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DS.Color.bgChrome.opacity(chromeBackgroundOpacity))
        }
    }

    @ViewBuilder
    private var terminalArea: some View {
        if sessionStore.isTerminalExpanded {
            // Terminal area — soft gradient transition (no hard Divider)
            if let session = sessionStore.activeSession {
                if session.hasStarted {
                    SplitPaneView(
                        node: session.splitRoot,
                        launchClaude: session.projectPath != nil,
                        generation: session.generation,
                        customCommand: session.customCommand,
                        sessionStore: sessionStore
                    )
                } else {
                    placeholderView(L10n.shared.clickTabToStart)
                        .onTapGesture {
                            sessionStore.startSessionIfNeeded(session.id)
                        }
                }
            } else if sessionStore.sessions.isEmpty {
                placeholderView(L10n.shared.noSessions)
            } else {
                placeholderView(L10n.shared.selectProject)
            }
        }
    }

    private var panelBackground: some View {
        ZStack {
            // System blur so what's behind the window reads as frosted
            // glass instead of sharp text bleeding through. Only mounted
            // while the user actually has transparency dialed in.
            if sessionStore.panelOpacity < 1 {
                PanelBlurBackground(intensity: sessionStore.panelBlur, isDark: themeIsDark)
            }
            Color(nsColor: theme.background).opacity(chromeBackgroundOpacity)
        }
    }

    @ViewBuilder
    private var dropTargetOverlay: some View {
        if isDropTargeted {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(DS.Color.accent.opacity(0.08))
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(DS.Color.accent, lineWidth: 2)
                }
                .overlay {
                    Text(L10n.shared.dropToOpen)
                        .font(DS.Font.bodyMedium)
                        .foregroundStyle(DS.Color.accent)
                }
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var commandPaletteOverlay: some View {
        if sessionStore.showCommandPalette,
           let session = sessionStore.activeSession {
            let dir = session.projectPath ?? session.workingDirectory
            ZStack {
                Color.black.opacity(0.3)
                    .onTapGesture { sessionStore.showCommandPalette = false }
                VStack {
                    CommandPaletteView(
                        currentDirectory: dir,
                        onExecute: { command in
                            TerminalManager.shared.sendCommand(to: session.focusedPaneId, command: command)
                        },
                        onDismiss: { sessionStore.showCommandPalette = false }
                    )
                    .padding(.top, 60)
                    Spacer()
                }
            }
        }
    }

    @ViewBuilder
    private var filePreviewOverlay: some View {
        if let preview = sessionStore.filePreview {
            ZStack {
                Color.black.opacity(0.3)
                    .onTapGesture { sessionStore.filePreview = nil }
                FilePreviewView(request: preview) {
                    sessionStore.filePreview = nil
                }
                .padding(20)
            }
        }
    }

    private var panelChrome: some View {
        VStack(spacing: 0) {
            topBar
            checkpointBar
            if let issue = sessionStore.fileAccessIssue {
                HStack(alignment: .top) {
                    FileAccessIssueView(issue: issue)
                    Button(L10n.shared.close) { sessionStore.fileAccessIssue = nil }
                }
                .padding(10)
                Divider()
            }
            terminalArea
        }
        .background { panelBackground }
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .dropDestination(for: URL.self) { urls, _ in
            handleFolderDrop(urls)
        } isTargeted: { isDropTargeted = $0 }
        .overlay { dropTargetOverlay }
        .overlay { commandPaletteOverlay }
        .overlay { filePreviewOverlay }
    }

    var body: some View {
        panelChrome
        .onAppear {
            sessionStore.refreshLastCheckpoint()
        }
        .onChange(of: sessionStore.activeSessionId) {
            sessionStore.refreshLastCheckpoint()
        }
        .onChange(of: showRestoreConfirmation) {
            sessionStore.setDialogVisible(anyDialogVisible, owner: Self.dialogOwner)
        }
        .onChange(of: showAgentMenu) {
            sessionStore.setDialogVisible(anyDialogVisible, owner: Self.dialogOwner)
        }
        .onChange(of: queuePresentation.showsButton) {
            if !queuePresentation.showsButton { showTaskQueue = false }
        }
        .onChange(of: showTaskQueue) {
            sessionStore.setDialogVisible(anyDialogVisible, owner: Self.dialogOwner)
        }
        .sheet(isPresented: $showPrivacySettings) { PrivacyControlsView(sessionStore: sessionStore) }
        .sheet(isPresented: $showConversations) { ExternalConversationView(sessionStore: sessionStore) }
        .sheet(isPresented: $showResources) {
            AgentResourceInventoryView(directory: resourceDirectory, initialProvider: selectedProvider)
        }
        .onChange(of: showResources) {
            sessionStore.setDialogVisible(anyDialogVisible, owner: Self.dialogOwner)
        }
        .sheet(isPresented: $showGitReview) {
            GitReviewView(directory: gitReviewDirectory)
        }
        .onChange(of: showGitReview) {
            sessionStore.setDialogVisible(anyDialogVisible, owner: Self.dialogOwner)
        }
        .sheet(isPresented: $sessionStore.showAttentionCenter, onDismiss: { sessionStore.closeAttentionCenter() }) {
            AgentAttentionView(sessionStore: sessionStore)
        }
        .sheet(isPresented: $sessionStore.showQuotaCenter, onDismiss: { sessionStore.closeQuotaCenter() }) {
            ProviderQuotaView(sessionStore: sessionStore)
        }
        .onChange(of: showConversations) {
            sessionStore.setDialogVisible(anyDialogVisible, owner: Self.dialogOwner)
        }
        .onChange(of: showPrivacySettings) {
            sessionStore.setDialogVisible(anyDialogVisible, owner: Self.dialogOwner)
        }
        .onChange(of: showSettings) {
            sessionStore.setDialogVisible(anyDialogVisible, owner: Self.dialogOwner)
        }
        .onChange(of: sessionStore.showCommandPalette) {
            sessionStore.setDialogVisible(anyDialogVisible, owner: Self.dialogOwner)
        }
        .onChange(of: sessionStore.filePreview) {
            sessionStore.setDialogVisible(anyDialogVisible, owner: Self.dialogOwner)
        }
        .onDisappear {
            sessionStore.setDialogVisible(false, owner: Self.dialogOwner)
        }
        .alert(L10n.shared.restoreCheckpointTitle, isPresented: $showRestoreConfirmation) {
            Button(L10n.shared.restoreLastCheckpoint, role: .destructive) {
                sessionStore.restoreLastCheckpoint()
            }
            Button(L10n.shared.cancel, role: .cancel) {}
        } message: {
            Text(L10n.shared.restoreCheckpointMessage)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            if notification.object is TerminalPanel {
                sessionStore.isWindowFocused = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if notification.object is TerminalPanel {
                sessionStore.isWindowFocused = false
            }
        }
    }

    private func buildClaudeCommand(mode: String) -> String {
        var parts = ["claude"]
        if mode != "new" { parts.append("--\(mode)") }
        if claudeUseChrome { parts.append("--chrome") }
        if claudeSkipPermissions { parts.append("--dangerously-skip-permissions") }
        return parts.joined(separator: " ")
    }

    private func commandForSelectedAgent(mode: String = "new") -> String? {
        let command: String
        if selectedProvider == .claude { command = buildClaudeCommand(mode: mode) }
        else if selectedProvider == .openCode && mode == "continue" { command = "opencode --continue" }
        else { command = selectedProvider.launchCommand }
        let preference = modelPreferences[selectedProvider] ?? AgentModelPreference()
        if mode == "new", !preference.effort.isEmpty,
           let levels = modelCatalog[selectedProvider]?.first(where: { $0.id == preference.model })?.efforts,
           !levels.contains(preference.effort) { return nil }
        return preference.command(command, for: selectedProvider, resuming: mode != "new")
    }

    private func launchSelectedAgent(mode: String = "new", inCurrentPane: Bool = false) {
        guard let command = commandForSelectedAgent(mode: mode) else { return }
        showAgentMenu = false
        if inCurrentPane {
            sessionStore.launchAgent(command: command)
        } else {
            sessionStore.createAgentSession(command: command)
        }
    }

    private var queuePresentation: AgentQueuePresentation {
        AgentQueuePresentation(canEnqueue: sessionStore.canEnqueueTask,
                               hasTasks: !(sessionStore.activeSession?.taskQueue.tasks.isEmpty ?? true),
                               persistenceUnavailable: sessionStore.queuePersistenceUnavailable,
                               deliveryPaused: sessionStore.queueDeliveryPaused,
                               hasRecovery: sessionStore.queueRecoveryBackupURL != nil)
    }

    private var queueRejectionMessage: String? {
        switch sessionStore.activeSession?.taskQueue.rejection(for: queuedTaskDraft) {
        case .promptTooLarge: return L10n.shared.queuePromptTooLarge
        case .pendingLimit: return L10n.shared.queuePendingLimit
        case .textLimit: return L10n.shared.queueTextLimit
        case .emptyPrompt, nil: return nil
        }
    }

    private var taskQueueContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.shared.queueTitle)
                .font(.system(size: 13, weight: .semibold))
            if sessionStore.queuePersistenceUnavailable {
                Text(L10n.shared.queuePersistenceUnavailable).font(.system(size: 11)).foregroundStyle(.secondary)
            } else if queuePresentation.showsNeedsAgent {
                Text(L10n.shared.queueNeedsAgent).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if sessionStore.queueDeliveryPaused {
                Text(L10n.shared.queueSaveFailed).font(.system(size: 11)).foregroundStyle(.secondary)
                Button(L10n.shared.queueResume) { sessionStore.resumeTaskQueue() }
                    .disabled(sessionStore.queuePersistenceUnavailable)
            }
            if let backup = sessionStore.queueRecoveryBackupURL {
                Text(L10n.shared.queueRecovered + "\n" + backup.path)
                    .font(.system(size: 11)).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if queuePresentation.showsComposer {
                TextField(L10n.shared.queuePromptPlaceholder, text: $queuedTaskDraft, axis: .vertical)
                    .lineLimit(2...4)
                    .textFieldStyle(.roundedBorder)
                if let message = queueRejectionMessage {
                    Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Button(L10n.shared.queueAddTask) {
                    if sessionStore.enqueueTask(queuedTaskDraft) { queuedTaskDraft = "" }
                }
                .disabled(sessionStore.activeSession?.taskQueue.rejection(for: queuedTaskDraft) != nil)
            }

            if let session = sessionStore.activeSession, !session.taskQueue.tasks.isEmpty {
                let queue = session.taskQueue
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(queue.tasks) { task in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: task.state == .running ? "play.circle.fill" :
                                        task.state == .completed ? "checkmark.circle.fill" :
                                        task.state == .cancelled ? "xmark.circle" : "clock")
                                    .foregroundStyle(task.state == .running ? DS.Color.statusWorking : DS.Color.textTertiary)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(task.prompt).font(.system(size: 11)).lineLimit(2)
                                    if task.deliveryPhase == .preparing {
                                        Text(L10n.shared.queuePreparing).font(.system(size: 10)).foregroundStyle(.secondary)
                                    }
                                    if task.state == .running {
                                        Button(L10n.shared.queueCancelRunning) {
                                            sessionStore.cancelQueuedTask(sessionId: session.id, taskId: task.id)
                                        }
                                        .font(.system(size: 10))
                                        .disabled(sessionStore.queuePersistenceUnavailable)
                                    }
                                    if let prompt = queue.retryPrompt(for: task.id) {
                                        Text(L10n.shared.queueUncertain).font(.system(size: 10)).foregroundStyle(.secondary)
                                        if queuePresentation.showsComposer {
                                            Button(L10n.shared.queueReviewRetry) { queuedTaskDraft = prompt }
                                                .font(.system(size: 10))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 260)
            } else if queuePresentation.showsComposer {
                Text(L10n.shared.queueEmptyHint)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(width: 280)
    }

    private var modelPreferenceControls: some View {
        let provider = selectedProvider
        let preference = modelPreferences[provider] ?? AgentModelPreference()
        let catalog = modelCatalog[provider]
        let efforts = catalog?.first(where: { $0.id == preference.model })?.efforts ?? provider.reasoningEfforts
        let valid = commandForSelectedAgent() != nil
        return VStack(alignment: .leading, spacing: 4) {
            if provider.supportsModelSelection {
                TextField(L10n.shared.agentModelDefault, text: Binding(
                    get: { modelPreferences[provider]?.model ?? "" },
                    set: { value in
                        var next = modelPreferences[provider] ?? AgentModelPreference()
                        next.model = value
                        modelPreferences[provider] = next
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
            }
            if provider == .claude || provider == .codex {
                Button(L10n.shared.agentLoadCachedModels) {
                    loadingModelCatalog.insert(provider)
                    let home = FileManager.default.homeDirectoryForCurrentUser
                    let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap {
                        $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil
                    }
                    Task {
                        let models = await Task.detached(priority: .utility) {
                            AgentModelCatalog.read(provider: provider, home: home, codexHome: codexHome)
                        }.value
                        modelCatalog[provider] = models
                        loadingModelCatalog.remove(provider)
                    }
                }
                .font(.system(size: 10))
                .disabled(loadingModelCatalog.contains(provider))
                if let catalog, !catalog.isEmpty {
                    Menu(L10n.shared.agentCachedModels) {
                        ForEach(catalog, id: \.id) { entry in
                            Button(entry.id) {
                                var next = modelPreferences[provider] ?? AgentModelPreference()
                                next.model = entry.id
                                modelPreferences[provider] = next
                            }
                        }
                    }
                    .font(.system(size: 11))
                } else if catalog != nil {
                    Text(L10n.shared.agentCachedModelsEmpty).font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            if !provider.reasoningEfforts.isEmpty {
                Picker(L10n.shared.agentEffort, selection: Binding(
                    get: { modelPreferences[provider]?.effort ?? "" },
                    set: { value in
                        var next = modelPreferences[provider] ?? AgentModelPreference()
                        next.effort = value
                        modelPreferences[provider] = next
                    }
                )) {
                    Text(L10n.shared.agentDefault).tag("")
                    ForEach(efforts, id: \.self) { value in Text(value).tag(value) }
                    if !preference.effort.isEmpty && !efforts.contains(preference.effort) {
                        Text(preference.effort + " (?)").tag(preference.effort)
                    }
                }
                .font(.system(size: 11))
            }
            if !valid {
                Text(L10n.shared.agentInvalidPreferences)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
            } else if provider.supportsModelSelection {
                Text(L10n.shared.agentModelNewOnly)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .onChange(of: modelPreferences) {
            var saved = AgentModelPreference.load(from: UserDefaults.standard.data(forKey: AgentModelPreference.defaultsKey))
            for (provider, preference) in modelPreferences where preference.arguments(for: provider) != nil {
                if !preference.effort.isEmpty,
                   let levels = modelCatalog[provider]?.first(where: { $0.id == preference.model })?.efforts,
                   !levels.contains(preference.effort) { continue }
                saved[provider] = preference
            }
            UserDefaults.standard.set(AgentModelPreference.encode(saved), forKey: AgentModelPreference.defaultsKey)
        }
    }

    private var agentMenuContent: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker(L10n.shared.agentProvider, selection: $selectedProvider) {
                ForEach(AgentProvider.allCases, id: \.self) { provider in
                    Text(provider.displayName).tag(provider)
                }
            }
            .padding(.horizontal, 12)

            Text(availableProviders.map { $0.contains(selectedProvider) ? L10n.shared.agentInstalled : L10n.shared.agentNotInstalled }
                 ?? L10n.shared.agentAvailabilityUnknown)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
            Text(selectedProvider.supportsManagedQueue ? L10n.shared.agentQueueSupported : L10n.shared.agentQueueUnavailable)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)

            modelPreferenceControls
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                agentMenuItem(title: L10n.shared.newSessionTitle, subtitle: L10n.shared.newAgentTab,
                               icon: "plus.circle.fill", color: .green) {
                    launchSelectedAgent()
                }
                .disabled(commandForSelectedAgent() == nil)
                agentMenuItem(title: L10n.shared.currentAgentPane, subtitle: L10n.shared.startFresh,
                               icon: "terminal", color: .blue) {
                    launchSelectedAgent(inCurrentPane: true)
                }
                .disabled(!sessionStore.canLaunchAgent || commandForSelectedAgent() == nil)

                if selectedProvider.supportsManagedQueue {
                    agentMenuItem(title: L10n.shared.continueTitle, subtitle: L10n.shared.continueLastSession,
                                   icon: "arrow.right.circle.fill", color: .blue) {
                        launchSelectedAgent(mode: "continue")
                    }
                }
                if selectedProvider == .claude {
                    agentMenuItem(title: L10n.shared.resumeTitle, subtitle: L10n.shared.pickConversation,
                                   icon: "clock.arrow.circlepath", color: .orange) {
                        launchSelectedAgent(mode: "resume")
                    }
                    Divider().padding(.vertical, 4)
                    Toggle(isOn: $claudeUseChrome) {
                        Label(L10n.shared.useChrome, systemImage: "globe")
                            .font(.system(size: 12))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .padding(.horizontal, 12)
                    Toggle(isOn: $claudeSkipPermissions) {
                        Label(L10n.shared.skipPermissions, systemImage: "exclamationmark.shield.fill")
                            .font(.system(size: 12))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .padding(.horizontal, 12)
                }
            }
            .disabled(availableProviders.map { !$0.contains(selectedProvider) } ?? false)
            Divider()
            agentMenuItem(title: L10n.shared.gitReview, subtitle: L10n.shared.gitReviewHint,
                          icon: "arrow.triangle.branch", color: .secondary) {
                guard let session = sessionStore.activeSession else { return }
                gitReviewDirectory = session.projectPath ?? session.workingDirectory
                showAgentMenu = false
                showGitReview = true
            }.disabled(sessionStore.activeSession == nil)
            agentMenuItem(title: L10n.shared.resourceInventory, subtitle: L10n.shared.resourceInventoryHint,
                          icon: "puzzlepiece.extension", color: .secondary) {
                guard let session = sessionStore.activeSession else { return }
                resourceDirectory = session.projectPath ?? session.workingDirectory
                showAgentMenu = false
                showResources = true
            }.disabled(sessionStore.activeSession == nil)
            agentMenuItem(title: L10n.shared.quotaCenter, subtitle: L10n.shared.quotaCenterHint,
                          icon: "gauge.with.dots", color: .secondary) {
                showAgentMenu = false
                sessionStore.openQuotaCenter()
            }
            agentMenuItem(title: L10n.shared.attentionCenter, subtitle: L10n.shared.attentionCenterHint,
                          icon: "eye.fill", color: .secondary) {
                showAgentMenu = false
                sessionStore.openAttentionCenter()
            }
            agentMenuItem(title: L10n.shared.conversations, subtitle: L10n.shared.conversationResume,
                          icon: "clock.arrow.circlepath", color: .secondary) {
                showAgentMenu = false
                showConversations = true
            }
            agentMenuItem(title: L10n.shared.reopenClosedTab, subtitle: L10n.shared.reopenClosedTabHint,
                          icon: "arrow.uturn.backward", color: .secondary) {
                showAgentMenu = false
                sessionStore.reopenClosedTab()
            }.disabled(!sessionStore.canReopenClosedTab)
            agentMenuItem(title: L10n.shared.newTerminal, subtitle: L10n.shared.newShellDescription,
                           icon: "terminal.fill", color: .secondary) {
                showAgentMenu = false
                sessionStore.createQuickSession()
            }
        }
        .padding(.vertical, 8)
        .frame(width: 246)
        .task {
            if let session = sessionStore.activeSession,
               let provider = session.paneOwners[session.focusedPaneId]?.provider {
                selectedProvider = provider
            }
            availableProviders = nil
            let directory = sessionStore.activeSession?.workingDirectory ?? NSHomeDirectory()
            let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            let available = await Task.detached(priority: .utility) {
                try? AgentLaunchEnvironment.resolve(shell: shell, directory: directory).availableProviders
            }.value
            guard !Task.isCancelled else { return }
            availableProviders = available
        }
    }

    @ViewBuilder
    private var settingsMenuContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker(L10n.shared.preferredProjectAgent, selection: $preferredProjectAgent) {
                Text(L10n.shared.agentAutomatic).tag("automatic")
                Text(L10n.shared.newShellDescription).tag("shell")
                ForEach(AgentProvider.allCases, id: \.self) { provider in
                    Text(provider.displayName).tag(provider.rawValue)
                }
            }
            .font(.system(size: 11))
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            Divider()

            Button(L10n.shared.privacyTitle) {
                showPrivacySettings = true
                showSettings = false
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            Divider().padding(.vertical, 6)

            Text(L10n.shared.theme)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 12)
                .padding(.bottom, 4)

            ForEach(TerminalTheme.allThemes) { theme in
                Button {
                    TerminalManager.shared.setTheme(theme.id)
                    selectedThemeId = theme.id
                    sessionStore.currentTheme = theme
                } label: {
                    HStack(spacing: DS.Spacing.sm) {
                        // Theme swatch — bg with foreground accent dot, no border
                        ZStack(alignment: .bottomTrailing) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color(nsColor: theme.background))
                            Circle()
                                .fill(Color(nsColor: theme.foreground))
                                .frame(width: 5, height: 5)
                                .padding(2)
                        }
                        .frame(width: 16, height: 16)
                        Text(theme.name)
                            .font(DS.Font.title)
                            .foregroundStyle(DS.Color.textPrimary)
                        Spacer()
                        if theme.id == selectedThemeId {
                            NotchyIcon(kind: .done, size: 11)
                                .foregroundStyle(DS.Color.accent)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, DS.Spacing.md)
                .padding(.vertical, 3)
            }

            Divider().padding(.vertical, 6)

            // Font family picker
            Text(L10n.shared.font)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 12)
                .padding(.bottom, 4)

            Menu {
                Button {
                    TerminalManager.shared.setFontName(nil)
                    currentFontName = nil
                } label: {
                    Label(L10n.shared.fontAuto,
                          systemImage: currentFontName == nil ? "checkmark" : "")
                }
                Divider()
                ForEach(availableMonoFonts, id: \.self) { name in
                    Button {
                        TerminalManager.shared.setFontName(name)
                        currentFontName = name
                    } label: {
                        Label(name, systemImage: currentFontName == name ? "checkmark" : "")
                    }
                }
            } label: {
                HStack(spacing: DS.Spacing.sm) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(currentFontName ?? L10n.shared.fontAuto)
                            .font(DS.Font.title)
                            .foregroundStyle(DS.Color.textPrimary)
                            .lineLimit(1)
                        if currentFontName == nil {
                            // Show what "Auto" actually resolved to so the
                            // user knows which font is rendering right now.
                            Text(TerminalManager.shared.resolvedDefaultFontFamily)
                                .font(DS.Font.caption)
                                .foregroundStyle(DS.Color.textTertiary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    NotchyIcon(kind: .chevronUpDown, size: 10)
                        .foregroundStyle(DS.Color.textTertiary)
                }
                .padding(.horizontal, DS.Spacing.sm)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                        .fill(DS.Color.hoverTint)
                )
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .padding(.horizontal, DS.Spacing.md)

            Divider().padding(.vertical, 6)

            Text(L10n.shared.fontSize)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 12)
                .padding(.bottom, 4)

            HStack(spacing: 6) {
                Button(action: {
                    TerminalManager.shared.decreaseFontSize()
                    currentFontSize = TerminalManager.shared.fontSize
                }) {
                    Image(systemName: "minus")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 28, height: 28)
                        .background(DS.Color.hoverTint)
                        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Text("\(Int(currentFontSize))pt")
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 36)

                Button(action: {
                    TerminalManager.shared.increaseFontSize()
                    currentFontSize = TerminalManager.shared.fontSize
                }) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 28, height: 28)
                        .background(DS.Color.hoverTint)
                        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    TerminalManager.shared.resetFontSize()
                    currentFontSize = TerminalManager.shared.fontSize
                } label: {
                    Text(L10n.shared.reset)
                        .font(.system(size: 11))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(DS.Color.hoverTint)
                        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
            }
            .padding(.horizontal, 12)

            Divider().padding(.vertical, 6)

            Text(L10n.shared.transparencyLabel)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 12)
                .padding(.bottom, 4)

            HStack(spacing: 8) {
                Slider(
                    value: Binding(
                        get: { 1 - sessionStore.panelOpacity },
                        set: { sessionStore.panelOpacity = 1 - $0 }
                    ),
                    in: 0...0.5
                )
                Text("\(Int((1 - sessionStore.panelOpacity) * 100))%")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
                    .frame(width: 36, alignment: .trailing)
            }
            .padding(.horizontal, 12)

            Text(L10n.shared.blurLabel)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 4)

            HStack(spacing: 8) {
                Slider(value: $sessionStore.panelBlur, in: 0...1)
                Text("\(Int(sessionStore.panelBlur * 100))%")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
                    .frame(width: 36, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .disabled(sessionStore.panelOpacity >= 1)
            .opacity(sessionStore.panelOpacity >= 1 ? 0.4 : 1)

            Divider().padding(.vertical, 6)

            Toggle(isOn: $useGPURenderer) {
                Text(L10n.shared.gpuRenderingLabel)
                    .font(.system(size: 11, weight: .medium))
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .padding(.horizontal, 12)
            .onChange(of: useGPURenderer) { _, newValue in
                TerminalManager.shared.setUseGPURenderer(newValue)
            }

            Text(L10n.shared.gpuRenderingHint)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.top, 2)

            Divider().padding(.vertical, 6)

            Text(L10n.shared.languageLabel)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 12)
                .padding(.bottom, 4)

            ForEach(AppLanguage.allCases, id: \.rawValue) { lang in
                Button {
                    L10n.shared.language = lang
                } label: {
                    HStack(spacing: 8) {
                        Text(lang.displayName)
                            .font(.system(size: 12))
                        Spacer()
                        if lang == L10n.shared.language {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(.accentColor)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 2)
            }

            Divider().padding(.vertical, 6)

            Toggle(isOn: $globalHotkeyEnabled) {
                Text(L10n.shared.hotkeySettingLabel)
                    .font(.system(size: 12))
            }
            .toggleStyle(.checkbox)
            .padding(.horizontal, 12)

            // What the shortcut actually does, always visible: the permission
            // hint below only appears when access is missing, so on a machine
            // where it was already granted the setting would otherwise name a
            // key without ever explaining it.
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.shared.hotkeySettingDescription)
                if globalHotkeyEnabled {
                    Text(L10n.shared.hotkeyTypingCaveat)
                }
            }
            .font(.system(size: 10))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.top, 2)

            if !hotkeyListenAccessGranted {
                Button {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.open")
                            .font(.system(size: 10))
                        Text(L10n.shared.hotkeyPermissionHint)
                        Spacer()
                        Text(L10n.shared.openInputMonitoringSettings)
                            .foregroundColor(.accentColor)
                    }
                    .font(.system(size: 10))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.top, 2)
            }

            Divider().padding(.vertical, 6)

            Button {
                FileAccessHelp.showHelp()
                showSettings = false
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 12))
                    Text(L10n.shared.fileAccessTitle)
                        .font(.system(size: 12))
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)

            Button {
                NotificationCenter.default.post(name: .NotchyCheckForUpdates, object: nil)
                showSettings = false
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 12))
                    Text(L10n.shared.checkForUpdates)
                        .font(.system(size: 12))
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
        }
        .padding(.vertical, 8)
        .frame(width: 240)
        .onAppear {
            // Refresh in case the user installed/uninstalled a mono font
            // since the last time the popover was shown.
            availableMonoFonts = TerminalManager.availableMonospacedFontFamilies()
            hotkeyListenAccessGranted = CGPreflightListenEventAccess()
        }
    }

    private func agentMenuItem(title: String, subtitle: String, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 16))
                    .foregroundColor(color)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func placeholderView(_ message: String) -> some View {
        Color(nsColor: theme.background)
            .overlay {
                Text(message)
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .accessibilityLabel(message)
            }
    }
}
