import SwiftUI
import AppKit

/// Native AppKit divider for split panes. Owns its own mouse handling
/// instead of relying on a SwiftUI `DragGesture` because the gesture
/// competes (and frequently loses) against adjacent NSViewRepresentable
/// terminals that set `acceptsFirstMouse = true`. Cursor handling uses
/// a tracking area so it survives SwiftUI layout updates that don't
/// re-invalidate cursor rects.
class ResizeCursorNSView: NSView {
    var isHorizontal = true
    /// Fires on mouseDown so the caller can snapshot the starting ratio.
    var onDragBegan: (() -> Void)?
    /// Caller of `onDragChanged` receives the signed delta in points along the
    /// resize axis (horizontal divider → x; vertical → y) since drag start.
    var onDragChanged: ((CGFloat) -> Void)?
    var onDragEnded: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    private var trackingArea: NSTrackingArea?
    private var dragStartLocation: NSPoint?

    override init(frame: NSRect) {
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = trackingArea {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited, .cursorUpdate, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    private var resizeCursor: NSCursor {
        isHorizontal ? .resizeLeftRight : .resizeUpDown
    }

    override func cursorUpdate(with event: NSEvent) {
        resizeCursor.set()
    }

    override func mouseEntered(with event: NSEvent) {
        resizeCursor.set()
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        // Only revert hover if not currently dragging — drag keeps hover state.
        if dragStartLocation == nil {
            onHoverChanged?(false)
        }
    }

    override func mouseDown(with event: NSEvent) {
        dragStartLocation = event.locationInWindow
        onDragBegan?()
        resizeCursor.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartLocation else { return }
        let current = event.locationInWindow
        let delta = isHorizontal ? (current.x - start.x) : (current.y - start.y)
        onDragChanged?(delta)
        resizeCursor.set()
    }

    override func mouseUp(with event: NSEvent) {
        dragStartLocation = nil
        onDragEnded?()
        // Only clear hover if mouse actually left the divider bounds.
        let local = convert(event.locationInWindow, from: nil)
        if !bounds.contains(local) {
            onHoverChanged?(false)
        }
    }
}

struct ResizeCursorView: NSViewRepresentable {
    var isHorizontal: Bool
    var onDragBegan: () -> Void
    var onDragChanged: (CGFloat) -> Void
    var onDragEnded: () -> Void
    var onHoverChanged: (Bool) -> Void

    func makeNSView(context: Context) -> ResizeCursorNSView {
        let view = ResizeCursorNSView()
        view.isHorizontal = isHorizontal
        view.translatesAutoresizingMaskIntoConstraints = false
        view.onDragBegan = onDragBegan
        view.onDragChanged = onDragChanged
        view.onDragEnded = onDragEnded
        view.onHoverChanged = onHoverChanged
        return view
    }

    func updateNSView(_ nsView: ResizeCursorNSView, context: Context) {
        nsView.isHorizontal = isHorizontal
        nsView.onDragBegan = onDragBegan
        nsView.onDragChanged = onDragChanged
        nsView.onDragEnded = onDragEnded
        nsView.onHoverChanged = onHoverChanged
    }
}

struct SplitDividerView<First: View, Second: View>: View {
    let splitId: UUID
    let direction: SplitDirection
    let ratio: CGFloat
    @Bindable var sessionStore: SessionStore
    @ViewBuilder let first: () -> First
    @ViewBuilder let second: () -> Second

    @State private var isDragging = false
    @State private var isHovering = false
    @State private var dragStartRatio: CGFloat = 0
    private let dividerThickness: CGFloat = 7

    var body: some View {
        GeometryReader { geo in
            let total = direction == .horizontal ? geo.size.width : geo.size.height
            let firstSize = total * ratio - dividerThickness / 2
            let secondSize = total * (1 - ratio) - dividerThickness / 2

            if direction == .horizontal {
                HStack(spacing: 0) {
                    first().frame(width: max(firstSize, 40))
                    dividerHandle(total: total, isHorizontal: true)
                    second().frame(width: max(secondSize, 40))
                }
            } else {
                VStack(spacing: 0) {
                    first().frame(height: max(firstSize, 40))
                    dividerHandle(total: total, isHorizontal: false)
                    second().frame(height: max(secondSize, 40))
                }
            }
        }
    }

    private func dividerHandle(total: CGFloat, isHorizontal: Bool) -> some View {
        ResizeCursorView(
            isHorizontal: isHorizontal,
            onDragBegan: {
                // Snapshot the ratio at the moment the drag begins. The native
                // delta is absolute from mouseDown, so we add it to this fixed
                // anchor instead of the live `ratio` (which itself updates
                // during the drag and would otherwise compound).
                dragStartRatio = ratio
                isDragging = true
            },
            onDragChanged: { delta in
                let newRatio = dragStartRatio + delta / total
                sessionStore.updateSplitRatio(splitId, ratio: newRatio)
            },
            onDragEnded: {
                isDragging = false
                sessionStore.persistSplitRatio()
                if let paneId = sessionStore.activeSession?.focusedPaneId {
                    TerminalManager.shared.focusTerminal(for: paneId)
                }
            },
            onHoverChanged: { hovering in
                isHovering = hovering
            }
        )
        .frame(
            width: isHorizontal ? dividerThickness : nil,
            height: isHorizontal ? nil : dividerThickness
        )
        .background(
            isDragging ? DS.Color.accent.opacity(0.65)
            : (isHovering ? DS.Color.accent.opacity(0.25) : DS.Color.borderHairline)
        )
    }
}

struct PaneControlsView: View {
    let paneId: UUID
    @Bindable var sessionStore: SessionStore
    @State private var isHovering = false
    @State private var showPreviousOutput = false
    @State private var showPromptNavigation = false
    @State private var showImageAttachment = false
    @State private var showDictation = false
    @State private var dictationInstance: UUID?
    private var dictationOwner: String { "dictation-" + paneId.uuidString }
    private var imageAttachmentOwner: String { "image-attachment-" + paneId.uuidString }
    private var promptNavigationOwner: String { "prompt-navigation-" + paneId.uuidString }
    private var previousOutputOwner: String { "previous-output-" + paneId.uuidString }

    var body: some View {
        HStack(spacing: DS.Spacing.xxs) {
            if sessionStore.previousOutput(for: paneId) != nil {
                Button { showPreviousOutput = true } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 11))
                        .foregroundStyle(DS.Color.textSecondary)
                        .frame(width: 20, height: 18)
                }
                .buttonStyle(DSPaneControlStyle())
                .help(L10n.shared.previousOutput)
                .accessibilityLabel(L10n.shared.previousOutput)
                .popover(isPresented: $showPreviousOutput) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.shared.previousOutput).font(.headline)
                        Text(L10n.shared.previousOutputHint).font(.caption).foregroundStyle(.secondary)
                        ScrollView {
                            Text(sessionStore.previousOutput(for: paneId) ?? "")
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.padding(12).frame(width: 470, height: 300)
                }
            }
            if let image = sessionStore.imageAttachments[paneId] {
                Button { showImageAttachment = true } label: {
                    if let thumbnail = image.thumbnail {
                        Image(decorative: thumbnail, scale: 1).resizable().scaledToFit().frame(width: 20, height: 18)
                    } else {
                        Image(systemName: "photo").font(.system(size: 11)).frame(width: 20, height: 18)
                    }
                }.buttonStyle(DSPaneControlStyle())
                    .help(L10n.shared.imageAttachment)
                    .accessibilityLabel(L10n.shared.imageAttachment)
                    .popover(isPresented: $showImageAttachment) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(L10n.shared.imageAttachment).font(.headline)
                            if let current = sessionStore.imageAttachments[paneId] {
                                Text(current.token ?? L10n.shared.imageAttachmentUnconfirmed).font(.caption).foregroundStyle(.secondary)
                                if let thumbnail = current.thumbnail {
                                    Image(decorative: thumbnail, scale: 1).resizable().scaledToFit().frame(maxWidth: 400, maxHeight: 300)
                                }
                            }
                            Button(L10n.shared.imageAttachmentClear) {
                                sessionStore.clearImageAttachment(paneId)
                                showImageAttachment = false
                            }
                        }.padding(12)
                    }
            }
            if sessionStore.activeSession?.paneOwners[paneId]?.provider != nil {
                Button { showPromptNavigation = true } label: {
                    Image(systemName: "list.bullet.indent").font(.system(size: 11))
                        .foregroundStyle(DS.Color.textSecondary).frame(width: 20, height: 18)
                }.buttonStyle(DSPaneControlStyle())
                    .help(L10n.shared.promptNavigation)
                    .accessibilityLabel(L10n.shared.promptNavigation)
                    .popover(isPresented: $showPromptNavigation) { PromptNavigationView(paneId: paneId) }
            }
            if TerminalManager.shared.terminalInstance(for: paneId) != nil {
                Button {
                    dictationInstance = TerminalManager.shared.terminalInstance(for: paneId)
                    showDictation = dictationInstance != nil
                } label: {
                    Image(systemName: "mic").font(.system(size: 11)).foregroundStyle(DS.Color.textSecondary).frame(width: 20, height: 18)
                }.buttonStyle(DSPaneControlStyle())
                    .help(L10n.shared.dictation)
                    .accessibilityLabel(L10n.shared.dictation)
                    .popover(isPresented: $showDictation) {
                        if let instance = dictationInstance {
                            LocalDictationView(paneId: paneId, instanceId: instance)
                        }
                    }
            }
            controlButton(icon: .splitLeft, help: L10n.shared.splitLeft) {
                sessionStore.splitFocusedPane(direction: .horizontal, placeNewBefore: true)
            }
            controlButton(icon: .splitRight, help: L10n.shared.splitRight) {
                sessionStore.splitFocusedPane(direction: .horizontal)
            }
            controlButton(icon: .splitUp, help: L10n.shared.splitUp) {
                sessionStore.splitFocusedPane(direction: .vertical, placeNewBefore: true)
            }
            controlButton(icon: .splitDown, help: L10n.shared.splitDown) {
                sessionStore.splitFocusedPane(direction: .vertical)
            }
            Rectangle()
                .fill(DS.Color.borderSubtle)
                .frame(width: 1, height: 12)
                .padding(.horizontal, 2)
            controlButton(icon: .close, help: L10n.shared.closePane) {
                sessionStore.closeFocusedPane()
            }
        }
        .padding(.horizontal, DS.Spacing.xs)
        .padding(.vertical, 4)
        // The live blur is only worth its compositing cost while the controls
        // are actually being used; at rest (opacity 0.5) a flat tint is
        // indistinguishable and costs nothing.
        .background(
            RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                .fill(isHovering
                      ? AnyShapeStyle(.ultraThinMaterial)
                      : AnyShapeStyle(DS.Color.bgElevated.opacity(0.78)))
        )
        .opacity(isHovering ? 1 : 0.5)
        .onChange(of: showPreviousOutput) { sessionStore.setDialogVisible(showPreviousOutput, owner: previousOutputOwner) }
        .onChange(of: sessionStore.previousOutput(for: paneId) == nil) { if sessionStore.previousOutput(for: paneId) == nil { showPreviousOutput = false } }
        .onChange(of: showPromptNavigation) { sessionStore.setDialogVisible(showPromptNavigation, owner: promptNavigationOwner) }
        .onChange(of: showImageAttachment) { sessionStore.setDialogVisible(showImageAttachment, owner: imageAttachmentOwner) }
        .onChange(of: showDictation) { sessionStore.setDialogVisible(showDictation, owner: dictationOwner) }
        .onChange(of: sessionStore.imageAttachments[paneId] == nil) { if sessionStore.imageAttachments[paneId] == nil { showImageAttachment = false } }
        .onDisappear {
            sessionStore.setDialogVisible(false, owner: previousOutputOwner)
            sessionStore.setDialogVisible(false, owner: promptNavigationOwner)
            sessionStore.setDialogVisible(false, owner: imageAttachmentOwner)
            sessionStore.setDialogVisible(false, owner: dictationOwner)
        }
        .onHover { hovering in
            withAnimation(DS.Motion.swift) { isHovering = hovering }
        }
    }

    private func controlButton(icon: NotchyIconKind, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            NotchyIcon(kind: icon, size: 12)
                .foregroundStyle(DS.Color.textSecondary)
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(DSPaneControlStyle())
        .help(help)
        .accessibilityLabel(help)
    }
}

struct SplitPaneView: View {
    let node: SplitNode
    let launchClaude: Bool
    let generation: Int
    var customCommand: String? = nil
    @Bindable var sessionStore: SessionStore

    private var focusedPaneId: UUID? {
        sessionStore.activeSession?.focusedPaneId
    }

    /// A split root always holds at least two panes, so the shape of the root
    /// answers this without walking the tree and allocating an id array on
    /// every pane's body evaluation.
    private var hasMultiplePanes: Bool {
        if case .split = sessionStore.activeSession?.splitRoot { return true }
        return false
    }

    var body: some View {
        switch node {
        case .pane(let paneId, let workingDirectory):
            Group {
                if let session = sessionStore.activeSession,
                   session.requiresConversationResume(paneId),
                   let reference = session.conversationRefs[paneId] {
                    ConversationResumePlaceholder(paneId: paneId, reference: reference, sessionStore: sessionStore)
                } else {
                    TerminalSessionView(
                        sessionId: paneId,
                        workingDirectory: workingDirectory,
                        launchClaude: launchClaude && sessionStore.activeSession?.plainShellOnly != true,
                        generation: generation,
                        customCommand: customCommand,
                        conversation: sessionStore.activeSession?.conversationRefs[paneId],
                        ignoreProjectConfig: sessionStore.activeSession?.plainShellOnly == true
                    )
                }
            }
            .overlay(alignment: .topTrailing) {
                if focusedPaneId == paneId {
                    PaneControlsView(paneId: paneId, sessionStore: sessionStore)
                        .padding(6)
                }
            }
            // Focused pane indicator: subtle inner accent stripe on the
            // top edge, no heavy stroke. Reads as "this is active" without
            // adding a hard border to every pane.
            .overlay(alignment: .top) {
                if hasMultiplePanes && focusedPaneId == paneId {
                    LinearGradient(
                        colors: [DS.Color.accent.opacity(0.85), DS.Color.accent.opacity(0)],
                        startPoint: .top, endPoint: .bottom
                    )
                    .frame(height: 2)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .animation(DS.Motion.swift, value: focusedPaneId)

        case .split(let splitId, let direction, let first, let second, let ratio):
            SplitDividerView(
                splitId: splitId,
                direction: direction,
                ratio: ratio,
                sessionStore: sessionStore
            ) {
                SplitPaneView(node: first, launchClaude: launchClaude, generation: generation, customCommand: customCommand, sessionStore: sessionStore)
            } second: {
                SplitPaneView(node: second, launchClaude: launchClaude, generation: generation, customCommand: customCommand, sessionStore: sessionStore)
            }
        }
    }
}
