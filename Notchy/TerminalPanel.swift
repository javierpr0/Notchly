import AppKit
import SwiftUI

class ClickThroughHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

class TerminalPanel: NSPanel {
    private let sessionStore: SessionStore
    private static let collapsedHeight: CGFloat = 44
    private var expandedHeight: CGFloat = 500
    private var isAdjustingFrame = false

    private static let savedWidthKey = "panelWidth"
    private static let savedHeightKey = "panelHeight"

    init(sessionStore: SessionStore) {
        self.sessionStore = sessionStore

        let savedWidth = CGFloat(UserDefaults.standard.double(forKey: Self.savedWidthKey))
        let savedHeight = CGFloat(UserDefaults.standard.double(forKey: Self.savedHeightKey))
        let width = savedWidth > 0 ? savedWidth : 720
        let height = savedHeight > 0 ? savedHeight : 400

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )

        expandedHeight = height

        isFloatingPanel = true
        level = .floating
        isMovableByWindowBackground = false
        backgroundColor = .clear
        hasShadow = true
        isOpaque = false
        animationBehavior = .none
        hidesOnDeactivate = false
        minSize = NSSize(width: 480, height: 300)

        let contentView = PanelContentView(
            sessionStore: sessionStore,
            onClose: { [weak self] in self?.hidePanel() },
            onToggleExpand: { [weak self] in self?.handleToggleExpand() }
        )
        let hosting = ClickThroughHostingView(rootView: contentView)
        self.contentView = hosting

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidResignKey),
            name: NSWindow.didResignKeyNotification,
            object: self
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey),
            name: NSWindow.didBecomeKeyNotification,
            object: self
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHidePanel),
            name: .NotchyHidePanel,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExpandPanel),
            name: .NotchyExpandPanel,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDidResize),
            name: NSWindow.didResizeNotification,
            object: self
        )

        // After a live drag of the panel edge, SwiftUI/AppKit can leave the
        // terminal without firstResponder. The user keeps typing into nothing
        // until they click back into the terminal. Restoring focus on the
        // resize-end boundary fixes the "text only appears after click" bug.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDidEndLiveResize),
            name: NSWindow.didEndLiveResizeNotification,
            object: self
        )
    }

    @objc private func handleDidEndLiveResize() {
        guard isKeyWindow,
              let paneId = sessionStore.activeSession?.focusedPaneId else { return }
        TerminalManager.shared.focusTerminal(for: paneId)
    }

    private var lastKnownWidth: CGFloat = 0
    private var lastKnownCenterX: CGFloat = 0

    @objc private func handleDidResize() {
        guard !isAdjustingFrame && lastKnownWidth > 0 && frame.width != lastKnownWidth else {
            lastKnownWidth = frame.width
            lastKnownCenterX = frame.origin.x + frame.width / 2
            return
        }
        isAdjustingFrame = true
        var newFrame = frame
        newFrame.origin.x = lastKnownCenterX - frame.width / 2
        if let screen = screen ?? NSScreen.main {
            let visibleFrame = screen.visibleFrame
            newFrame.origin.x = max(visibleFrame.minX, newFrame.origin.x)
            newFrame.origin.x = min(visibleFrame.maxX - newFrame.width, newFrame.origin.x)
        }
        super.setFrameOrigin(newFrame.origin)
        lastKnownWidth = frame.width
        lastKnownCenterX = newFrame.origin.x + frame.width / 2
        isAdjustingFrame = false
        persistSize()
    }

    private func persistSize() {
        guard sessionStore.isTerminalExpanded, frame.height > Self.collapsedHeight else { return }
        UserDefaults.standard.set(Double(frame.width), forKey: Self.savedWidthKey)
        UserDefaults.standard.set(Double(frame.height), forKey: Self.savedHeightKey)
        expandedHeight = frame.height
    }

    /// Positions under `rect` on the screen that owns it. The screen must be
    /// passed by the caller: `NSScreen.main` tracks the key window, so when
    /// another app is frontmost it names the wrong display.
    func showPanel(below rect: NSRect, on ownerScreen: NSScreen?) {
        guard let screen = ownerScreen ?? NSScreen.screens.first(where: {
            $0.frame.minX <= rect.midX && rect.midX <= $0.frame.maxX
        }) ?? NSScreen.main else { return }
        let panelWidth = frame.width
        let panelHeight = frame.height
        let x = Self.clampX(rect.midX - panelWidth / 2, width: panelWidth, in: screen)
        let y = screen.visibleFrame.maxY - panelHeight
        setFrameOrigin(NSPoint(x: x, y: y))
        makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: .NotchyNotchStatusChanged, object: nil)
        ensureTerminalFocus()
    }

    func showPanelCentered(on screen: NSScreen) {
        let screenFrame = screen.frame
        let panelWidth = frame.width
        let panelHeight = frame.height
        let x = Self.clampX(screenFrame.midX - panelWidth / 2, width: panelWidth, in: screen)
        let y = screenFrame.maxY - panelHeight
        setFrameOrigin(NSPoint(x: x, y: y))
        makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: .NotchyNotchStatusChanged, object: nil)
        ensureTerminalFocus()
    }

    /// Keeps the panel's left edge on-screen and its right edge from spilling
    /// past the visible area, so the tab strip and side buttons stay reachable
    /// even when the status item is near the right edge of the menu bar.
    private static func clampX(_ x: CGFloat, width: CGFloat, in screen: NSScreen) -> CGFloat {
        let visible = screen.visibleFrame
        return max(visible.minX, min(x, visible.maxX - width))
    }

    // Fallback for show paths where windowDidBecomeKey races (notch hover open
    // on a non-activating panel often sees isKeyWindow == false on the first
    // dispatched tick). Runs unconditionally one runloop later; focusTerminal
    // is a cheap no-op when the right responder is already set.
    private func ensureTerminalFocus() {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let paneId = self.sessionStore.activeSession?.focusedPaneId else { return }
            TerminalManager.shared.focusTerminal(for: paneId)
        }
    }

    func hidePanel() {
        orderOut(nil)
    }

    private func handleToggleExpand() {
        updateOpacity()
        if sessionStore.isTerminalExpanded {
            // Expanding: restore saved height, anchor top edge
            let newHeight = expandedHeight
            var newFrame = frame
            newFrame.origin.y -= (newHeight - frame.height)
            newFrame.size.height = newHeight
            minSize = NSSize(width: 480, height: 300)
            setFrame(newFrame, display: true, animate: false)
        } else {
            // Collapsing: save current height, shrink to tab bar only
            expandedHeight = frame.height
            let newHeight = Self.collapsedHeight
            var newFrame = frame
            newFrame.origin.y += (frame.height - newHeight)
            newFrame.size.height = newHeight
            minSize = NSSize(width: 480, height: Self.collapsedHeight)
            setFrame(newFrame, display: true, animate: false)
        }
    }

    @objc private func handleHidePanel() {
        hidePanel()
    }

    @objc private func handleExpandPanel() {
        handleToggleExpand()
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        updateOpacity()
        // Restore keyboard focus to the active terminal pane. Without this, typing
        // goes to whatever SwiftUI control happens to hold firstResponder (often
        // nothing), so characters disappear until the user clicks on the terminal.
        // Defer one runloop tick so SwiftUI's own firstResponder churn (palette
        // close, settings close, tab switch) settles before we take it back.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.isKeyWindow,
                  let paneId = self.sessionStore.activeSession?.focusedPaneId else { return }
            TerminalManager.shared.focusTerminal(for: paneId)
        }
    }

    @objc private func windowDidResignKey(_ notification: Notification) {
        if !sessionStore.isPinned && !sessionStore.isShowingDialog && attachedSheet == nil && childWindows?.isEmpty ?? true {
            hidePanel()
        }
        updateOpacity()
    }

    private func updateOpacity() {
        let collapsed = !sessionStore.isTerminalExpanded
        let unfocused = !isKeyWindow
        // Collapsed + unfocused: dim the whole window
        alphaValue = (collapsed && unfocused) ? 0.8 : 1.0
        // Expanded + unfocused: clear window background so SwiftUI chrome
        // transparency shows through (terminal stays opaque via its own view)
        backgroundColor = .clear
    }

    override func sendEvent(_ event: NSEvent) {
        super.sendEvent(event)
        // First click on a non-key panel: ClickThroughHostingView overrides
        // acceptsFirstMouse so the click reaches the SwiftUI controls during
        // activation itself. (A manual re-dispatch of the same event here ran
        // it through the whole pipeline twice — double-firing controls.)
        // After any mouseUp, if SwiftUI grabbed firstResponder (or dropped it
        // entirely) and the user isn't in a text field, restore focus to the
        // active terminal. Without this, typing disappears after clicks on
        // tabs / toolbar buttons until the user clicks inside the terminal.
        if event.type == .leftMouseUp {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isKeyWindow else { return }
                if self.shouldRestoreTerminalFocus(),
                   let paneId = self.sessionStore.activeSession?.focusedPaneId {
                    TerminalManager.shared.focusTerminal(for: paneId)
                }
            }
        }
    }

    private func shouldRestoreTerminalFocus() -> Bool {
        // Don't steal focus while the command palette, search, or settings are open.
        guard !sessionStore.showCommandPalette else { return false }
        // If a real text input has focus (NSTextField/NSText/NSTextView/SwiftUI
        // TextField), leave it alone. We can't broadly bail on NSTextInputClient
        // because SwiftTerm itself conforms to NSTextInputClient — using that
        // heuristic blocked the restore-on-pane-switch path.
        let responder = firstResponder
        if responder is NSText || responder is NSTextView || responder is NSTextField { return false }
        if let view = responder as? NSView,
           view is ClickThroughTerminalView == false,
           let inputClient = view as? NSTextInputClient,
           inputClient.hasMarkedText() == true {
            return false
        }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // While a real text field has focus (rename field, search box, palette
        // input), panel shortcuts must not fire over standard text editing:
        // Cmd+S during a rename used to create a checkpoint mid-typing. Mirror
        // of shouldRestoreTerminalFocus — SwiftTerm is an NSView, not an
        // NSText/NSTextView/NSTextField, so terminals are unaffected.
        let responder = firstResponder
        if responder is NSText || responder is NSTextView || responder is NSTextField {
            return super.performKeyEquivalent(with: event)
        }

        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers ?? ""

        if mods == .command && chars == "s" {
            sessionStore.createCheckpointForActiveSession()
            return true
        }
        if mods == .command && chars == "t" {
            sessionStore.createQuickSession()
            return true
        }
        // Cmd+D → split right (new pane on the right)
        if mods == .command && chars == "d" {
            sessionStore.splitFocusedPane(direction: .horizontal)
            return true
        }
        // Cmd+Shift+D → split down (new pane below)
        if mods == [.command, .shift] && chars == "d" {
            sessionStore.splitFocusedPane(direction: .vertical)
            return true
        }
        // Cmd+Opt+D → split left (current pane stays on the right)
        if mods == [.command, .option] && chars == "d" {
            sessionStore.splitFocusedPane(direction: .horizontal, placeNewBefore: true)
            return true
        }
        // Cmd+Opt+Shift+D → split up (current pane stays below)
        if mods == [.command, .option, .shift] && chars == "d" {
            sessionStore.splitFocusedPane(direction: .vertical, placeNewBefore: true)
            return true
        }
        if mods == [.command, .shift] && chars.lowercased() == "t" {
            sessionStore.reopenClosedTab()
            return true
        }
        // Cmd+W → close focused pane (Cmd+Shift+W also works)
        if mods == .command && chars == "w" {
            sessionStore.closeFocusedPane()
            return true
        }
        // Cmd+Shift+W → close focused pane
        if mods == [.command, .shift] && chars == "w" {
            sessionStore.closeFocusedPane()
            return true
        }
        // Cmd+] → next pane
        if mods == .command && chars == "]" {
            sessionStore.focusNextPane()
            return true
        }
        // Cmd+[ → previous pane
        if mods == .command && chars == "[" {
            sessionStore.focusPreviousPane()
            return true
        }
        // Cmd+1-9 → jump to nth tab
        if mods == .command, let digit = chars.first?.wholeNumberValue, (1...9).contains(digit) {
            let index = digit - 1
            if index < sessionStore.sessions.count {
                sessionStore.selectSession(sessionStore.sessions[index].id)
            }
            return true
        }
        // Cmd+ / Cmd- / Cmd+0 → font size
        if mods == .command && (chars == "+" || chars == "=") {
            TerminalManager.shared.increaseFontSize()
            return true
        }
        if mods == .command && chars == "-" {
            TerminalManager.shared.decreaseFontSize()
            return true
        }
        if mods == .command && chars == "0" {
            TerminalManager.shared.resetFontSize()
            return true
        }
        // Cmd+F → search in terminal. With the file preview open, fall through
        // to the responder chain so its NSTextView gets the find bar instead.
        if mods == .command && chars == "f" {
            if sessionStore.filePreview != nil {
                return super.performKeyEquivalent(with: event)
            }
            toggleSearch()
            return true
        }
        // Cmd+P → command palette
        if mods == .command && chars == "p" {
            sessionStore.showCommandPalette.toggle()
            return true
        }
        // Cmd+Shift+Left/Right → move active tab
        if mods == [.command, .shift] {
            if event.keyCode == 123, let id = sessionStore.activeSessionId {
                sessionStore.moveSessionLeft(id)
                return true
            }
            if event.keyCode == 124, let id = sessionStore.activeSessionId {
                sessionStore.moveSessionRight(id)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    private func toggleSearch() {
        guard let paneId = sessionStore.activeSession?.focusedPaneId,
              let terminal = TerminalManager.shared.terminals[paneId] as? ClickThroughTerminalView else { return }
        if terminal.searchController.isVisible {
            terminal.searchController.hide()
        } else {
            terminal.searchController.show(in: terminal)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
