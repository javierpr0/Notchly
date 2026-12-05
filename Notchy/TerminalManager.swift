import AppKit
import SwiftTerm
import os

struct PaneCompletionInfo {
    let summary: String
    let hadError: Bool
}

class ClickThroughTerminalView: LocalProcessTerminalView {
    private var securityDelegate: TerminalSecurityDelegate?
    var sessionId: UUID?
    var directoryUpdates = DirectoryUpdateGate()
    private var fileActionRequestID = UUID()
    private var keyMonitor: Any?
    private var clickMonitor: Any?
    private var rightClickMonitor: Any?
    private var statusDebounceTimer: Timer?
    var isInitializing = false
    private let initializationGate = TerminalInitializationGate()
    private var lastOwner: TerminalOwner = .stopped
    private var lastTurnStatus: TerminalStatus = .idle
    private var pendingRedrawFlush = false
    let agentInstanceId = UUID()
    private(set) var managedAgentRequest: ManagedAgentLaunch?
    var resolvedAgentLaunch: ResolvedAgentLaunch?
    private var agentQueueChannel = AgentQueueChannel()
    private var agentReadinessTimer: Timer?

    func prepareManagedAgent(_ request: ManagedAgentLaunch) {
        managedAgentRequest = request
        publishAgentQueueState(completed: false)
    }

    func agentQueueEndpoint() -> AgentQueueEndpoint? {
        guard let paneId = sessionId, managedAgentRequest != nil else { return nil }
        return AgentQueueEndpoint(paneId: paneId, instanceId: agentInstanceId,
                                  phase: agentQueueChannel.phase, snapshot: agentPromptSnapshot())
    }

    private func agentPromptSnapshot() -> AgentPromptSnapshot {
        let terminal = getTerminal()
        let lines = extractTailLines(maxRows: Self.statusScanRows) ?? []
        let reading = TerminalStatusClassifier.evaluate(tailLines: lines)
        let cursor = terminal.getCursorLocation()
        let empty = managedAgentRequest.map {
            AgentPromptPolicy.emptyPrompt(kind: $0.kind, row: readRow(cursor.y, in: terminal), cursorColumn: cursor.x)
        } ?? false
        let start = max(0, terminal.rows - Self.statusScanRows)
        let body = lines.prefix(max(0, cursor.y - start)).joined(separator: "\n")
        let verified = resolvedAgentLaunch.map {
            AgentProcessProbe.verified(pid: process.shellPid, descriptor: process.childfd, executables: $0.processExecutables)
        } ?? false
        return AgentPromptSnapshot(processVerified: verified, processRunning: process.running,
                                    bracketedPaste: terminal.bracketedPasteMode, emptyPrompt: empty,
                                    working: reading.status == .working, waiting: reading.status == .waitingForInput,
                                    body: body)
    }

    func sendAgentPrompt(packet: String, instanceId: UUID) -> Bool {
        guard instanceId == agentInstanceId, let endpoint = agentQueueEndpoint(), endpoint.canSend else { return false }
        agentQueueChannel.submitted(snapshot: endpoint.snapshot)
        send(txt: packet)
        return true
    }

    func cancelAgentOperation(instanceId: UUID) -> Bool {
        guard instanceId == agentInstanceId, let endpoint = agentQueueEndpoint(),
              endpoint.snapshot.processVerified, endpoint.snapshot.processRunning else { return false }
        agentQueueChannel.cancelled()
        send(txt: "\u{1b}")
        updateAgentQueueState()
        return true
    }

    func updateAgentQueueState() {
        guard managedAgentRequest != nil, let id = sessionId,
              TerminalManager.shared.terminals[id] === self else { return }
        let oldPhase = agentQueueChannel.phase
        let completed = agentQueueChannel.observe(agentPromptSnapshot(), now: ProcessInfo.processInfo.systemUptime)
        if agentQueueChannel.phase == .ready && isInitializing {
            isInitializing = false
            initializationGate.cancel()
            alphaValue = 1
            needsDisplay = true
        }
        if oldPhase != agentQueueChannel.phase || completed { publishAgentQueueState(completed: completed) }
        if agentQueueChannel.needsConfirmation, process.running, agentReadinessTimer == nil {
            let timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
                self?.agentReadinessTimer = nil
                self?.updateAgentQueueState()
            }
            RunLoop.main.add(timer, forMode: .common)
            agentReadinessTimer = timer
        }
    }

    private func publishAgentQueueState(completed: Bool) {
        guard let id = sessionId else { return }
        SessionStore.shared.updateAgentQueueState(id, instanceId: agentInstanceId,
                                                  phase: agentQueueChannel.phase, completed: completed)
    }

    /// Re-arm on warm claims so output from the previous shell does not
    /// reveal the pane before its new directory and clear sequence.
    func beginInitialization() {
        alphaValue = 0
        isInitializing = true
        initializationGate.begin { [weak self] hadOutput in
            guard let self, self.isInitializing else { return }
            if hadOutput {
                self.isInitializing = false
                self.alphaValue = 1
                self.setNeedsDisplay(self.bounds)
            } else {
                self.revealAfterFailedSpawn(message: "Shell produced no output; revealing pane anyway.")
            }
        }
    }

    /// Forces the reveal when the shell dies without ever producing output
    /// (failed exec, rejected config shell): the data-chunk gate in
    /// `dataReceived` would otherwise keep this pane invisible forever.
    /// Writes an inline notice so the blank pane explains itself.
    func revealAfterFailedSpawn(message: String) {
        isInitializing = false
        initializationGate.cancel()
        Task { @MainActor in
            self.alphaValue = 1
            self.feed(text: "\r\n[Notchly] \(message)\r\n")
            self.setNeedsDisplay(self.bounds)
        }
    }

    // Autocomplete state
    private var autocompleteDebounceTimer: Timer?
    private var lastPromptInput: String = ""
    private var currentWorkingDir: String?
    // Stable directory used for CommandStore scoping (persistence + palette).
    // Set once when the pane spawns and NOT updated when the user runs `cd`,
    // so commands stay scoped to the project root, matching what the palette
    // reads (session.projectPath).
    private var commandStoreDirectory: String?
    private var ghostView: GhostTextView?
    private var currentGhostSuggestion: String?
    private var suggestions: [String] = []
    private var suggestionIndex = 0
    private var suggestionList: SuggestionListView?
    private var suggestionListOpen = false
    private var ghostPrivacyEpoch: UUID?
    private var privacyObserver: NSObjectProtocol?

    private var mouseUpMonitor: Any?
    private var linkClickOrigin: (point: NSPoint, timestamp: TimeInterval)?
    private(set) lazy var searchController = TerminalSearchController()

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        installSecurityDelegate()
        observePrivacyChanges()
        registerForDraggedTypes([.fileURL])
        installArrowKeyMonitor()
        installClickMonitor()
        installRightClickMonitor()
        installMouseUpMonitor()
        installScrollMonitor()
    }

    private var scrollMonitor: Any?

    func installScrollMonitor() {
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self,
                  self.window != nil,
                  let eventWindow = event.window,
                  eventWindow == self.window else { return event }

            let locationInView = self.convert(event.locationInWindow, from: nil)
            guard self.bounds.contains(locationInView) else { return event }

            let terminal = self.getTerminal()
            guard terminal.mouseMode != .off, event.deltaY != 0 else { return event }

            let lines = event.deltaY > 0 ? Int(max(1, event.deltaY)) : Int(min(-1, event.deltaY))
            let count = abs(lines)
            let arrow = lines > 0 ? "\u{1b}[A" : "\u{1b}[B"
            self.send(txt: String(repeating: arrow, count: count))
            return nil
        }
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        installSecurityDelegate()
        observePrivacyChanges()
        registerForDraggedTypes([.fileURL])
        installArrowKeyMonitor()
        installClickMonitor()
        installRightClickMonitor()
        installMouseUpMonitor()
        installScrollMonitor()
    }

    private func observePrivacyChanges() {
        privacyObserver = NotificationCenter.default.addObserver(forName: .notchlyPrivacyChanged, object: PrivacyPreferences.shared, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.clearGhostText()
                if PrivacyPreferences.shared.snapshot.values.zshImport, let dir = self.commandStoreDirectory {
                    CommandStore.shared.importHistoryIfNeeded(for: dir)
                }
            }
        }
    }

    private func installSecurityDelegate() {
        let delegate = TerminalSecurityDelegate(forwarding: self, canOpenLink: { [weak self] source in
            guard let self, source === self, let event = NSApp.currentEvent else { return false }
            guard event.type == .leftMouseUp, let origin = self.linkClickOrigin,
                  TerminalLinkRecognizer.isClick(distance: hypot(event.locationInWindow.x - origin.point.x, event.locationInWindow.y - origin.point.y),
                                                  elapsed: event.timestamp - origin.timestamp, clickCount: event.clickCount, selectedText: false) else { return false }
            return TerminalLinkActivation(
                commandPressed: event.modifierFlags.contains(.command),
                isMouseClick: event.type == .leftMouseDown || event.type == .leftMouseUp,
                sameWindow: self.window != nil && event.window === self.window,
                liveTerminal: self.sessionId.map { TerminalManager.shared.terminals[$0] === self } ?? false
            ).allowsOpening
        })
        securityDelegate = delegate
        terminalDelegate = delegate
        TerminalSecurityDelegate.blockOSC52(in: getTerminal())
    }

    deinit {
        if let token = privacyObserver { NotificationCenter.default.removeObserver(token) }
        agentReadinessTimer?.invalidate()
        statusDebounceTimer?.invalidate()
        statusDebounceTimer = nil
        autocompleteDebounceTimer?.invalidate()
        autocompleteDebounceTimer = nil
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = clickMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = rightClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = mouseUpMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = scrollMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    // Without this, makeFirstResponder calls scheduled while terminal.window
    // was still nil silently no-op, leaving the PTY receiving input via the
    // responder chain but the view not redrawing the cursor until a click.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // SwiftTerm's incremental invalidation is lost while detached (it
        // clears the emulator's dirty range even when setNeedsDisplay lands
        // on a window-less view), so re-arm a full repaint on re-attach.
        needsDisplay = true
        guard let window, window.isKeyWindow else { return }
        if window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
    }

    /// After a live resize (window drag, split divider drag) SwiftUI sometimes
    /// drops firstResponder onto its own host view and the terminal layer
    /// doesn't re-mark dirty. The cursor stops blinking and typed characters
    /// don't appear until the user clicks back into the terminal. Reclaim
    /// firstResponder and force a redraw at the resize boundary.
    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        needsDisplay = true
        guard let window, window.isKeyWindow else { return }
        if window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
    }

    private func installClickMonitor() {
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self, let id = self.sessionId,
                  let eventWindow = event.window,
                  eventWindow === self.window else { return event }
            let locationInView = self.convert(event.locationInWindow, from: nil)
            self.linkClickOrigin = self.bounds.contains(locationInView) ? (event.locationInWindow, event.timestamp) : nil
            if self.bounds.contains(locationInView) {
                if self.window?.firstResponder !== self {
                    self.window?.makeFirstResponder(self)
                }
                Task { @MainActor in
                    SessionStore.shared.focusPane(id)
                }
            }
            return event
        }
    }

    /// Intercept arrow key events locally and send standard VT100/xterm sequences
    /// to avoid kitty keyboard protocol (CSI u) encoding issues.
    /// Also handles autocomplete overlay navigation.
    private func installArrowKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, self.window?.firstResponder === self else { return event }

            if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .control,
               event.charactersIgnoringModifiers?.lowercased() == "v", self.pasteNativeImage() {
                return nil
            }

            // Ghost text: Tab accepts full suggestion, Right arrow accepts it too
            if self.currentGhostSuggestion != nil {
                let mods = event.modifierFlags.intersection([.shift, .option, .control, .command])

                if event.keyCode == 125 || event.keyCode == 126, mods.isEmpty || mods == .option {
                    if self.suggestionListOpen || mods == .option {
                        self.suggestionListOpen = true
                        self.moveSuggestion(event.keyCode == 125 ? 1 : -1)
                        return nil
                    }
                }
                if event.keyCode == 124 && mods == .option {
                    self.acceptGhostSuggestion(byWord: true)
                    return nil
                }
                if self.suggestionListOpen && event.keyCode == 36 && mods.isEmpty {
                    self.acceptGhostSuggestion()
                    return nil
                }

                // Tab → accept full ghost suggestion
                if event.keyCode == 48 && mods.isEmpty {
                    self.acceptGhostSuggestion()
                    return nil
                }
                // Right arrow (no mods) → accept full ghost suggestion
                if event.keyCode == 124 && mods.isEmpty {
                    self.acceptGhostSuggestion()
                    return nil
                }
                // Esc → dismiss ghost text
                if event.keyCode == 53 {
                    self.clearGhostText()
                    return nil
                }
            }

            // Shift+Enter → send newline sequence for Claude Code multiline input
            if event.keyCode == 36 && event.modifierFlags.contains(.shift) {
                self.send(txt: "\u{1b}[13;2u")
                return nil
            }

            // Option+<key> should produce the Latin character the OS generates
            // (e.g. Option+2 → @ on Spanish ISO layouts, Option+N → ñ, etc.),
            // not a Meta escape sequence. SwiftTerm's optionAsMetaKey=false doesn't
            // cover every layout reliably, so we forward event.characters ourselves
            // when Option (alone or with Shift) is held and the result is printable.
            if event.modifierFlags.contains(.option),
               !event.modifierFlags.contains(.command),
               !event.modifierFlags.contains(.control),
               let characters = event.characters,
               !characters.isEmpty,
               let first = characters.unicodeScalars.first,
               first.value >= 0x20, first.value != 0x7F {
                self.send(txt: characters)
                return nil
            }

            // Enter without overlay — record the command being executed
            if event.keyCode == 36 {
                self.recordCurrentCommand()
            }

            let arrowCode: String?
            switch event.keyCode {
            case 126: arrowCode = "A" // Up
            case 125: arrowCode = "B" // Down
            case 124: arrowCode = "C" // Right
            case 123: arrowCode = "D" // Left
            default: arrowCode = nil
            }

            guard let code = arrowCode else { return event }

            let mods = event.modifierFlags.intersection([.shift, .option, .control])
            if mods.isEmpty {
                self.send(txt: "\u{1b}[\(code)")
            } else {
                var modifier = 1
                if mods.contains(.shift) { modifier += 1 }
                if mods.contains(.option) { modifier += 2 }
                if mods.contains(.control) { modifier += 4 }
                self.send(txt: "\u{1b}[1;\(modifier)\(code)")
            }
            return nil // consume the event
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let items = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else {
            return false
        }
        // Strip control bytes from each dropped path before it reaches the
        // shell/Claude prompt — a filename may legally contain newline/CR/ESC
        // on APFS, none of which quoting or space-escaping contains.
        let safePaths = items.map { ShellSafety.stripControlCharacters($0.path) }
        // Both supported agent TUIs accept `@path` mentions; a bare shell
        // gets plain quoted paths instead.
        if let provider = currentOwner().provider {
            let prefix = provider == .hermes ? "@file:" : "@"
            let paths = safePaths.map { prefix + $0.replacingOccurrences(of: " ", with: "\\ ") }.joined(separator: " ")
            send(txt: paths)
        } else {
            let paths = safePaths.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
            send(txt: paths)
        }
        return true
    }

    private func currentOwner() -> TerminalOwner {
        AgentProcessProbe.owner(pid: process.shellPid, descriptor: process.childfd, running: process.running)
    }

    /// Status detection only inspects content near the bottom of the buffer
    /// (Claude's status line, prompt separator, "Esc to cancel"). Scanning the
    /// full terminal every 150ms wastes O(rows × cols) work during heavy output.
    private static let statusScanRows = 40

    // nonisolated: handed to translateToString, which invokes it from a
    // synchronous non-isolated context.
    private nonisolated static func cellCharacter(_ cell: CharData) -> Character {
        let ch = cell.getCharacter()
        return ch == "\u{0}" ? " " : ch
    }

    /// Reads columns [from, to) of `row` into a String, mapping NUL to space.
    /// `to` defaults to the full row width (trimmed right).
    ///
    /// Goes through the BufferLine directly instead of `terminal.getCharacter`:
    /// that path re-resolves the buffer line and bounds-checks on every single
    /// cell, and status detection reads 40 rows every 150 ms per streaming pane.
    /// `trimRight` also skips the blank tail, which is most of a typical row.
    private func readRow(_ row: Int, in terminal: Terminal, from: Int = 0, to: Int? = nil) -> String {
        guard let line = terminal.getLine(row: row) else { return "" }
        // translateToString indexes the cell array directly, so an out-of-range
        // column traps instead of returning a blank the way getCharacter did.
        // The cursor can legitimately sit at `cols` (pending wrap), so clamp.
        let start = max(0, min(from, line.count))
        guard let to else {
            return line.translateToString(trimRight: true, startCol: start, characterProvider: Self.cellCharacter)
        }
        let end = min(to, line.count)
        guard end > start else { return "" }
        return line.translateToString(startCol: start, endCol: end, characterProvider: Self.cellCharacter)
    }

    /// Reads only the last `maxRows` rows from the terminal buffer. Cheaper
    /// for status detection, which doesn't care about scrolled-off output.
    private func extractTailLines(maxRows: Int) -> [String]? {
        let terminal = getTerminal()
        guard terminal.rows >= 20 else { return nil }
        let start = max(0, terminal.rows - maxRows)
        var lineTexts: [String] = []
        lineTexts.reserveCapacity(terminal.rows - start)
        for row in start..<terminal.rows {
            lineTexts.append(readRow(row, in: terminal))
        }
        return lineTexts
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        // SwiftTerm delivers process output on the main queue by default;
        // timers, redraw coalescing and alpha writes below all depend on it.
        // Assert it so a future non-main dispatchQueue fails loudly in debug.
        dispatchPrecondition(condition: .onQueue(.main))
        super.dataReceived(slice: slice)

        guard let id = sessionId else { return }

        // Schedule one evaluation per burst, including startup output. Moving
        // its deadline on every chunk can starve readiness indefinitely.
        if statusDebounceTimer?.isValid != true {
            statusDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
                guard let self, TerminalManager.shared.terminals[id] === self else { return }
                self.evaluateStatus(for: id)
            }
        }

        // Log raw terminal output for session history
        if !isInitializing {
            if !slice.isEmpty {
                SessionHistoryManager.shared.appendData(Data(slice), for: id)
            }
        }

        // Reveal terminal after shell init + clear completes
        if isInitializing {
            initializationGate.receivedOutput(byteCount: slice.count)
            return
        }

        // SwiftTerm only invalidates the changed region and consumes its
        // dirty range; inside a non-activating, often non-key panel AppKit
        // can defer that partial flush until the next event, leaving typed
        // text invisible until a click (mouseDown is the only full redraw).
        // Coalesced full repaint + explicit flush (~30fps cap) closes that.
        if !pendingRedrawFlush {
            pendingRedrawFlush = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                guard let self else { return }
                self.pendingRedrawFlush = false
                let window = self.window
                // The forced full repaint exists because AppKit defers
                // SwiftTerm's partial invalidation in a non-key panel until
                // the next event, leaving typed text invisible until a click.
                // With the panel hidden (background sessions still streaming)
                // painting would be pure offscreen waste; dirty marks survive
                // and the show path repaints current state once.
                guard PaneRepaintPolicy.shouldPaint(
                    windowExists: window != nil,
                    windowIsKey: window?.isKeyWindow ?? false,
                    windowIsVisible: window?.isVisible ?? false,
                    paneRevealed: self.alphaValue > 0
                ) else { return }
                self.needsDisplay = true
                self.displayIfNeeded()
            }
        }

        // Trigger autocomplete evaluation
        triggerAutocomplete()
    }

    private func evaluateStatus(for id: UUID) {
        updateAgentQueueState()
        let owner = currentOwner()
        if !owner.sharesStatusIdentity(with: lastOwner) {
            lastTurnStatus = owner.provider == nil ? .idle : .unknown
            lastOwner = owner
        }
        // Only recognized agents need screen text for status or attachments.
        // The fresh owner probe still runs for every evaluation.
        let tailLines: [String]
        if owner.provider != nil {
            guard let lines = extractTailLines(maxRows: Self.statusScanRows) else { return }
            tailLines = lines
        } else {
            tailLines = []
        }
        let reading = TerminalStatusClassifier.evaluate(tailLines: tailLines, owner: owner, previous: lastTurnStatus)
        lastTurnStatus = reading.status

        Task { @MainActor in
            guard TerminalManager.shared.terminals[id] === self else { return }
            SessionStore.shared.updateTerminalOwner(id, owner: owner)
            if owner.provider == .claude || owner.provider == .codex {
                SessionStore.shared.observeImageAttachment(pane: id, instance: self.agentInstanceId, rows: tailLines)
            }
            SessionStore.shared.noteOutput(forPane: id)
            if let summary = reading.summary {
                SessionStore.shared.paneCompletionInfo[id] = PaneCompletionInfo(summary: summary, hadError: reading.hadError)
            }
            SessionStore.shared.updateTerminalStatus(id, status: reading.status)
        }
    }

    // MARK: - Autocomplete (Ghost Text)

    func setWorkingDirectory(_ dir: String) {
        currentWorkingDir = dir
        commandStoreDirectory = dir
        CommandStore.shared.importHistoryIfNeeded(for: dir)
        // Warm autocomplete before the user types, not during the keystroke.
        CommandStore.shared.prefetch(dir)
    }

    private func ensureGhostView() {
        guard ghostView == nil else { return }
        let gv = GhostTextView(frame: .zero)
        gv.font = font ?? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        addSubview(gv)
        ghostView = gv
    }

    private func triggerAutocomplete() {
        // Ghost text only renders in the pane that holds keyboard focus, so the
        // many background terminals streaming output don't need to schedule a
        // debounce timer or scan their buffer for suggestions nobody sees.
        guard window?.firstResponder === self else { return }
        autocompleteDebounceTimer?.invalidate()
        autocompleteDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { [weak self] _ in
            self?.evaluateAutocomplete()
        }
    }

    private func evaluateAutocomplete() {
        guard let dir = commandStoreDirectory else { return }
        guard !directoryUpdates.hasPending, let input = extractPromptInput() else {
            clearGhostText()
            lastPromptInput = ""
            return
        }

        guard input != lastPromptInput else { return }
        lastPromptInput = input

        guard input.count >= 2 else {
            clearGhostText()
            return
        }

        currentGhostSuggestion = nil
        ghostView?.ghostText = ""
        suggestionList?.commands = []
        let epoch = PrivacyPreferences.shared.snapshot.commandEpoch
        let directory = currentWorkingDir
        Task { [weak self] in
            let ranked = await AutocompleteEngine.shared.suggestions(for: input, in: dir)
                .map(\.command).filter { AutocompleteEditingPolicy.valid($0) }
            guard let self, PrivacyPreferences.shared.snapshot.commandEpoch == epoch,
                  !self.directoryUpdates.hasPending, self.lastPromptInput == input, self.currentWorkingDir == directory,
                  self.window?.firstResponder === self, self.extractPromptInput() == input,
                  let paneId = self.sessionId, TerminalManager.shared.terminals[paneId] === self else { return }
            guard let best = ranked.first else {
                self.clearGhostText()
                self.lastPromptInput = input
                return
            }
            self.suggestions = ranked
            self.suggestionIndex = 0
            self.showGhostText(full: best, typed: input)
            self.renderSuggestionList()
        }
    }

    private func showGhostText(full command: String, typed input: String) {
        ensureGhostView()
        guard let gv = ghostView else { return }

        // Show only the remaining part of the command after what's typed
        let remaining: String
        if command.hasPrefix(input) {
            remaining = String(command.dropFirst(input.count))
        } else {
            // Fuzzy match — show full command
            remaining = "  " + command
        }

        guard !remaining.trimmingCharacters(in: .whitespaces).isEmpty else {
            clearGhostText()
            return
        }

        currentGhostSuggestion = command
        ghostPrivacyEpoch = PrivacyPreferences.shared.snapshot.commandEpoch
        gv.font = font ?? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        gv.ghostText = remaining

        // Position at cursor. Use the same cell metrics SwiftTerm uses internally
        // (advancement of a monospaced glyph + ascent/descent/leading), otherwise
        // `frame.width / cols` drifts the further right the cursor moves because
        // SwiftTerm rounds each cell to the pixel grid and we don't.
        let terminal = getTerminal()
        let cursor = terminal.getCursorLocation()
        guard terminal.cols > 0, terminal.rows > 0 else { return }

        let cell = computeCellSize()
        guard cell.width > 0, cell.height > 0 else { return }

        let x = cell.width * CGFloat(cursor.x)
        // AppKit coordinates: y=0 is bottom, so invert.
        let y = frame.height - cell.height * CGFloat(cursor.y + 1)

        let size = gv.intrinsicContentSize
        gv.frame = NSRect(x: x, y: y, width: size.width, height: cell.height)
    }

    /// Mirrors SwiftTerm's internal cell dimension calculation so ghost text aligns
    /// exactly with the terminal grid.
    private func computeCellSize() -> CGSize {
        let font = self.font
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0

        let ctFont = font as CTFont
        var chars: [UniChar] = Array("W".utf16)
        var glyphs: [CGGlyph] = Array(repeating: 0, count: chars.count)
        CTFontGetGlyphsForCharacters(ctFont, &chars, &glyphs, chars.count)
        var advancement = CGSize.zero
        CTFontGetAdvancesForGlyphs(ctFont, .horizontal, glyphs, &advancement, 1)
        let snappedWidth = ceil(advancement.width * scale) / scale

        let ascent = CTFontGetAscent(ctFont)
        let descent = CTFontGetDescent(ctFont)
        let leading = CTFontGetLeading(ctFont)
        let height = ceil(ascent + descent + leading)

        return CGSize(width: max(1, snappedWidth), height: max(1, height))
    }

    private func moveSuggestion(_ delta: Int) {
        guard !suggestions.isEmpty, let input = extractPromptInput(), input == lastPromptInput else {
            clearGhostText()
            return
        }
        suggestionIndex = (suggestionIndex + delta + suggestions.count) % suggestions.count
        showGhostText(full: suggestions[suggestionIndex], typed: input)
        renderSuggestionList()
    }

    private func renderSuggestionList() {
        if suggestionList == nil {
            let view = SuggestionListView(frame: .zero)
            addSubview(view)
            suggestionList = view
        }
        guard let list = suggestionList else { return }
        list.commands = suggestionListOpen ? suggestions : []
        list.selected = suggestionIndex
        list.font = font
        let height = CGFloat(list.commands.count) * list.rowHeight
        guard height > 0, let ghostView else { return }
        let width = min(bounds.width, 420)
        let x = max(0, min(ghostView.frame.minX, bounds.width - width))
        let y = ghostView.frame.minY >= height ? ghostView.frame.minY - height : min(bounds.height - height, ghostView.frame.maxY)
        list.frame = NSRect(x: x, y: max(0, y), width: width, height: height)
    }

    private func clearGhostText() {
        currentGhostSuggestion = nil
        ghostPrivacyEpoch = nil
        lastPromptInput = ""
        ghostView?.ghostText = ""
        suggestions = []
        suggestionIndex = 0
        suggestionListOpen = false
        suggestionList?.commands = []
    }

    private func acceptGhostSuggestion(byWord: Bool = false) {
        guard ghostPrivacyEpoch == PrivacyPreferences.shared.snapshot.commandEpoch,
              let command = currentGhostSuggestion, let input = extractPromptInput(),
              input == lastPromptInput,
              let edit = AutocompleteEditingPolicy.insertion(command: command, input: input, byWord: byWord) else {
            clearGhostText()
            return
        }
        clearGhostText()
        // Insert only; record on the user's subsequent Enter, not on completion.
        send(txt: edit)
    }

    private func extractPromptInput() -> String? {
        let terminal = getTerminal()
        let cursor = terminal.getCursorLocation()
        guard process.running, !canScroll || scrollPosition >= 1,
              cursor.x > 0, cursor.x <= terminal.cols else { return nil }
        return AutocompleteEditingPolicy.input(
            beforeCursor: readRow(cursor.y, in: terminal, to: cursor.x),
            afterCursor: readRow(cursor.y, in: terminal, from: cursor.x),
            shellIsForeground: AgentProcessProbe.foregroundShell(pid: process.shellPid, descriptor: process.childfd),
            alternateBuffer: terminal.isCurrentBufferAlternate
        )
    }

    private func recordCurrentCommand() {
        guard let dir = commandStoreDirectory,
              let input = extractPromptInput(),
              input.count >= 2 else { return }
        CommandStore.shared.recordCommand(input, in: dir)
    }

    // MARK: - Command Blocks (Copy Output)

    private struct CommandBlock {
        let promptRow: Int
        let outputStartRow: Int
        let outputEndRow: Int
    }

    private func readBufferLine(absoluteRow: Int) -> String? {
        let terminal = getTerminal()
        guard let bufferLine = terminal.getScrollInvariantLine(row: absoluteRow) else { return nil }
        return bufferLine.translateToString(trimRight: true)
    }

    private static let blockPromptCharacters: Set<Character> = ["$", "%", ">", "\u{276F}"] // includes ❯

    private func isPromptLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        for (index, char) in trimmed.enumerated() {
            if index > 60 { break }
            if Self.blockPromptCharacters.contains(char) {
                let nextIdx = trimmed.index(trimmed.startIndex, offsetBy: index + 1, limitedBy: trimmed.endIndex)
                if nextIdx == nil || nextIdx == trimmed.endIndex || trimmed[nextIdx!] == " " {
                    return true
                }
            }
        }
        return false
    }

    /// Right-click hit-testing runs synchronously while the context menu is
    /// being built, so both buffer scans are bounded — a huge scrollback must
    /// not stall the main thread for tens of milliseconds finding where a
    /// block starts or ends.
    private static let maxPromptScanBack = 1_000
    private static let maxCommandBlockRows = 2_000

    private func findCommandBlock(at absoluteRow: Int) -> CommandBlock? {
        // Scan backward to find the prompt line
        var promptRow: Int? = nil
        for row in stride(from: absoluteRow, through: max(0, absoluteRow - Self.maxPromptScanBack), by: -1) {
            guard let line = readBufferLine(absoluteRow: row) else { break }
            if isPromptLine(line) {
                promptRow = row
                break
            }
        }
        guard let promptRow else { return nil }

        // Scan forward to find the next prompt (or end of buffer), bounded by
        // both the click position and a maximum block size.
        var endRow = promptRow
        let forwardLimit = min(absoluteRow + Self.maxPromptScanBack,
                               promptRow + Self.maxCommandBlockRows)
        for row in (promptRow + 1)...forwardLimit {
            guard let line = readBufferLine(absoluteRow: row) else {
                endRow = row - 1
                break
            }
            if isPromptLine(line) {
                endRow = row - 1
                break
            }
            endRow = row
        }

        let outputStart = promptRow + 1
        guard outputStart <= endRow else { return nil }
        return CommandBlock(promptRow: promptRow, outputStartRow: outputStart, outputEndRow: endRow)
    }

    private func extractOutputText(from block: CommandBlock) -> String? {
        var lines: [String] = []
        for row in block.outputStartRow...block.outputEndRow {
            if let line = readBufferLine(absoluteRow: row) {
                lines.append(line)
            }
        }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        guard !lines.isEmpty else { return nil }
        return lines.joined(separator: "\n")
    }

    private func installMouseUpMonitor() {
        mouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            guard let self,
                  let eventWindow = event.window,
                  eventWindow === self.window else { return event }
            let locationInView = self.convert(event.locationInWindow, from: nil)
            guard self.bounds.contains(locationInView) else { return event }

            DispatchQueue.main.async { [weak self] in
                guard let self, let text = self.getSelection(), !text.isEmpty else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }

            // ⌘-click routing. SwiftTerm's own handling only covers implicit
            // URL matches (via requestOpenLink); everything else is ours:
            //  - URL with a scheme      → pass through, SwiftTerm opens it
            //  - www./localhost token   → open in browser with a fixed-up scheme
            //  - existing file path     → inline preview (with optional :line)
            //  - existing directory     → open in Finder
            //  - anything else         → strip ⌘ so SwiftTerm doesn't try to
            //    open a bogus match (Finder "-50" error popup)
            self.fileActionRequestID = UUID()
            let mods = event.modifierFlags.intersection([.command, .option, .shift, .control])
            let click = self.linkClickOrigin.map {
                TerminalLinkRecognizer.isClick(distance: hypot(event.locationInWindow.x - $0.point.x, event.locationInWindow.y - $0.point.y),
                                                 elapsed: event.timestamp - $0.timestamp, clickCount: event.clickCount, selectedText: false)
            } ?? false
            if mods.isEmpty, click, let token = self.tokenUnder(event: event),
               let url = TerminalLinkRecognizer.webURL(token) {
                let requestID = self.fileActionRequestID
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.fileActionRequestID == requestID,
                          let paneId = self.sessionId, TerminalManager.shared.terminals[paneId] === self,
                          self.window?.firstResponder === self, self.getSelection()?.isEmpty != false else { return }
                    NSWorkspace.shared.open(url)
                }
            }
            if mods == .command, click {
                switch self.cmdClickAction(for: event) {
                case .passThrough:
                    return event
                case .openAsURL(let url):
                    NSWorkspace.shared.open(url)
                case .resolvePath(let token):
                    let directory = self.currentWorkingDir
                    let requestID = self.fileActionRequestID
                    let previewEpoch = SessionStore.shared.filePreviewEpoch
                    Task { [weak self] in
                        let hit = await Task.detached(priority: .utility) {
                            PreviewPathResolver.resolve(token, directory: directory)
                        }.value
                        guard let self, let hit, !self.directoryUpdates.hasPending, self.fileActionRequestID == requestID, self.currentWorkingDir == directory,
                              let paneId = self.sessionId, TerminalManager.shared.terminals[paneId] === self,
                              SessionStore.shared.activeSession?.focusedPaneId == paneId,
                              SessionStore.shared.filePreviewEpoch == previewEpoch else { return }
                        if hit.isDirectory { NSWorkspace.shared.open(hit.url) }
                        else { SessionStore.shared.filePreview = FilePreviewRequest(url: hit.url, line: hit.line, column: hit.column) }
                    }
                case .none:
                    break
                }
                if let stripped = NSEvent.mouseEvent(
                    with: event.type,
                    location: event.locationInWindow,
                    modifierFlags: event.modifierFlags.subtracting(.command),
                    timestamp: event.timestamp,
                    windowNumber: event.windowNumber,
                    context: nil,
                    eventNumber: event.eventNumber,
                    clickCount: event.clickCount,
                    pressure: event.pressure
                ) {
                    return stripped
                }
            }
            return event
        }
    }

    private static let urlSchemePrefixes = ["http://", "https://", "mailto:"]

    private enum CmdClickAction {
        case passThrough
        case openAsURL(URL)
        case resolvePath(String)
        case none
    }

    private func cmdClickAction(for event: NSEvent) -> CmdClickAction {
        guard let token = tokenUnder(event: event), !token.isEmpty else { return .none }
        let lower = token.lowercased()
        if Self.urlSchemePrefixes.contains(where: { lower.hasPrefix($0) }) {
            return .passThrough
        }
        if let url = TerminalLinkRecognizer.webURL(token) {
            return .openAsURL(url)
        }
        return directoryUpdates.hasPending ? .none : .resolvePath(token)
    }

    /// Returns the whitespace-delimited token under the click position,
    /// trimmed of common wrapping punctuation.
    private func tokenUnder(event: NSEvent) -> String? {
        let terminal = getTerminal()
        guard terminal.cols > 0, terminal.rows > 0 else { return nil }

        let point = convert(event.locationInWindow, from: nil)
        let cell = computeCellSize()
        guard cell.width > 0, cell.height > 0 else { return nil }
        let row = Int((bounds.height - point.y) / cell.height)
        let col = Int(point.x / cell.width)
        guard row >= 0, row < terminal.rows, col >= 0, col < terminal.cols else { return nil }
        let start = max(0, row - 2), end = min(terminal.rows, row + 3)
        let lines = (start..<end).map { readRow($0, in: terminal, to: terminal.cols) }
        return TerminalLinkRecognizer.token(rows: lines, row: row - start, column: col, columns: terminal.cols)
    }

    private func installRightClickMonitor() {
        rightClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { [weak self] event in
            guard let self,
                  let eventWindow = event.window,
                  eventWindow === self.window else { return event }
            let locationInView = self.convert(event.locationInWindow, from: nil)
            guard self.bounds.contains(locationInView) else { return event }

            self.showContextMenu(with: event)
            return nil // consume the event
        }
    }

    private func showContextMenu(with event: NSEvent) {
        let terminal = getTerminal()
        guard terminal.cols > 0, terminal.rows > 0 else { return }

        let point = convert(event.locationInWindow, from: nil)
        let cellHeight = frame.height / CGFloat(terminal.rows)

        let viewportRow = Int((frame.height - point.y) / cellHeight)
        let absoluteRow = viewportRow + terminal.buffer.yDisp

        let menu = NSMenu()

        if let block = findCommandBlock(at: absoluteRow),
           let outputText = extractOutputText(from: block) {
            let copyOutput = NSMenuItem(title: L10n.shared.copyOutput, action: #selector(copyBlockOutput(_:)), keyEquivalent: "")
            copyOutput.representedObject = outputText
            copyOutput.target = self
            menu.addItem(copyOutput)

            if let cmdLine = readBufferLine(absoluteRow: block.promptRow) {
                let copyCmd = NSMenuItem(title: L10n.shared.copyCommand, action: #selector(copyBlockOutput(_:)), keyEquivalent: "")
                let trimmed = cmdLine.trimmingCharacters(in: .whitespaces)
                var cmdText = trimmed
                for (index, char) in trimmed.enumerated() {
                    if Self.blockPromptCharacters.contains(char) {
                        let afterPrompt = trimmed.index(trimmed.startIndex, offsetBy: index + 1, limitedBy: trimmed.endIndex)
                        if let afterPrompt, afterPrompt < trimmed.endIndex {
                            cmdText = String(trimmed[afterPrompt...]).trimmingCharacters(in: .whitespaces)
                        }
                        break
                    }
                }
                copyCmd.representedObject = cmdText
                copyCmd.target = self
                menu.addItem(copyCmd)
            }

            menu.addItem(.separator())
        }

        let paste = NSMenuItem(title: L10n.shared.paste, action: #selector(pasteFromClipboard), keyEquivalent: "")
        paste.target = self
        menu.addItem(paste)

        if directoryUpdates.hasPending {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        let selection = getSelection()
        let line = readBufferLine(absoluteRow: absoluteRow)
        let directory = currentWorkingDir
        let lookup = Task.detached(priority: .utility) { () -> (URL, Bool)? in
            guard let url = Self.detectPathForContextMenu(selection: selection, line: line, directory: directory) else { return nil }
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return (url, isDirectory)
        }
        Task { [weak self, weak menu] in
            guard let (pathURL, isDir) = await lookup.value, let self, let menu,
                  let paneId = self.sessionId, TerminalManager.shared.terminals[paneId] === self,
                  self.currentWorkingDir == directory, !self.directoryUpdates.hasPending else { return }
            let pathMenu = NSMenu()
            let openItem = NSMenuItem(title: L10n.shared.openInFinder, action: #selector(openPathInFinder(_:)), keyEquivalent: "")
            openItem.representedObject = pathURL
            openItem.target = self
            pathMenu.addItem(openItem)

            if !isDir {
                let revealItem = NSMenuItem(title: L10n.shared.revealInFinder, action: #selector(revealPathInFinder(_:)), keyEquivalent: "")
                revealItem.representedObject = pathURL
                revealItem.target = self
                pathMenu.addItem(revealItem)
            }

            let copyPathItem = NSMenuItem(title: L10n.shared.copyPath, action: #selector(copyPath(_:)), keyEquivalent: "")
            copyPathItem.representedObject = pathURL.path
            copyPathItem.target = self
            pathMenu.addItem(copyPathItem)

            var index = menu.index(of: paste)
            guard index >= 0 else { return }
            for item in Array(pathMenu.items) {
                pathMenu.removeItem(item)
                menu.insertItem(item, at: index)
                index += 1
            }
            menu.insertItem(.separator(), at: index)
            menu.update()
        }

        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    /// Resolve a candidate path from the current selection, or from the line under the click.
    /// Returns a URL only if the path actually exists on disk.
    private nonisolated static func detectPathForContextMenu(selection: String?, line: String?, directory: String?) -> URL? {
        if let selected = selection?.trimmingCharacters(in: .whitespacesAndNewlines),
           !selected.isEmpty, !selected.contains("\n"), let url = resolveExistingPath(selected, directory: directory) { return url }
        guard let line else { return nil }
        for candidate in pathCandidates(in: line) {
            if let url = resolveExistingPath(candidate, directory: directory) { return url }
        }
        return nil
    }

    private nonisolated static func resolveExistingPath(_ raw: String, directory: String?) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip surrounding quotes and common trailing punctuation
        while let first = trimmed.first, first == "\"" || first == "'" || first == "(" || first == "[" {
            trimmed.removeFirst()
        }
        while let last = trimmed.last, last == "\"" || last == "'" || last == ")" || last == "]" || last == "," || last == ":" || last == ";" || last == "." {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return nil }

        // Handle file:// URLs
        if trimmed.lowercased().hasPrefix("file://"), let url = TerminalLinkPolicy.localFileURL(from: trimmed) {
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }

        // Expand ~ and resolve relative against cwd
        let expanded = (trimmed as NSString).expandingTildeInPath
        let absolutePath: String
        if expanded.hasPrefix("/") {
            absolutePath = expanded
        } else if let cwd = directory {
            absolutePath = (cwd as NSString).appendingPathComponent(expanded)
        } else {
            return nil
        }

        return FileManager.default.fileExists(atPath: absolutePath) ? URL(fileURLWithPath: absolutePath) : nil
    }

    /// Break a line into plausible path tokens. Paths can contain spaces, but we use
    /// whitespace splitting as a first pass; callers verify existence on disk.
    private nonisolated static func pathCandidates(in line: String) -> [String] {
        var tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        // Keep only tokens that look path-ish (contain /, start with ~, or end with a known ext)
        tokens = tokens.filter { $0.contains("/") || $0.hasPrefix("~") || $0.hasPrefix(".") }
        return tokens
    }

    @objc private func openPathInFinder(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func revealPathInFinder(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func copyPath(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    @objc private func copyBlockOutput(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func pasteFromClipboard() {
        paste(self)
    }

    func insertDictatedText(_ text: String) -> Bool {
        let owner = currentOwner()
        switch owner {
        case .shell:
            guard AgentProcessProbe.foregroundShell(pid: process.shellPid, descriptor: process.childfd),
                  !getTerminal().isCurrentBufferAlternate else { return false }
        case .agent(_, let identity):
            guard tcgetpgrp(process.childfd) == identity.pid,
                  let rows = extractTailLines(maxRows: Self.statusScanRows),
                  TerminalStatusClassifier.evaluate(tailLines: rows, owner: owner, previous: lastTurnStatus).status == .idle else { return false }
        default: return false
        }
        guard let packet = DictationInsertionPolicy.packet(text, bracketed: getTerminal().bracketedPasteMode) else { return false }
        clearGhostText()
        send(txt: packet)
        return true
    }

    private func pasteNativeImage() -> Bool {
        let owner = currentOwner()
        guard let provider = owner.provider, [.claude, .codex].contains(provider) else { return false }
        let pasteboard = NSPasteboard.general
        guard let type = pasteboard.availableType(from: [.png, .tiff]) else { return false }
        guard let pane = sessionId, TerminalManager.shared.terminals[pane] === self,
              let rows = extractTailLines(maxRows: Self.statusScanRows),
              let key = ImagePastePolicy.key(owner: owner, foregroundPID: tcgetpgrp(process.childfd),
                                            status: TerminalStatusClassifier.evaluate(tailLines: rows, owner: owner, previous: lastTurnStatus).status) else {
            return true
        }
        var receipt = ImageAttachment(instanceId: agentInstanceId, beforeTokens: ImagePastePolicy.tokens(rows))
        if let prior = SessionStore.shared.imageAttachments[pane], prior.token == nil, prior.expiresAt >= Date() {
            receipt.ambiguous = true
        }
        let revision = pasteboard.changeCount
        let data = pasteboard.data(forType: type)
        guard pasteboard.changeCount == revision, currentOwner() == owner,
              let refreshed = extractTailLines(maxRows: Self.statusScanRows),
              ImagePastePolicy.key(owner: owner, foregroundPID: tcgetpgrp(process.childfd),
                                   status: TerminalStatusClassifier.evaluate(tailLines: refreshed, owner: owner, previous: lastTurnStatus).status) != nil else { return true }
        clearGhostText()
        SessionStore.shared.beginImageAttachment(receipt, pane: pane)
        send(txt: key)
        if let data, data.count <= PreviewFileLoader.maxBytes {
            let receiptID = receipt.id
            Task { [weak self] in
                let thumbnail = await Task.detached(priority: .utility) { ImagePastePolicy.thumbnail(data) }.value
                guard let self, TerminalManager.shared.terminals[pane] === self else { return }
                SessionStore.shared.setImageThumbnail(thumbnail, pane: pane, receipt: receiptID)
            }
        }
        return true
    }

    override func paste(_ sender: Any) {
        if pasteNativeImage() { return }
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        guard let packet = TerminalPastePolicy.packet(for: text, bracketed: getTerminal().bracketedPasteMode) else { return }
        clearGhostText()
        send(txt: packet)
    }
}

class TerminalManager: NSObject, LocalProcessTerminalViewDelegate {
    static let shared = TerminalManager()

    /// Signposts for the terminal open path. Capture with Instruments
    /// (template "os_signpost") or:
    /// `log show --last 5m --predicate 'subsystem == "com.emac.notchly" AND category == "terminalOpen"'`
    private static let signposter = OSSignposter(subsystem: "com.emac.notchly", category: "terminalOpen")

    private static let fontSizeKey = "terminalFontSize"
    private static let fontNameKey = "terminalFontName"
    private static let themeKey = "terminalTheme"
    private static let defaultFontSize: CGFloat = 11
    private static let minFontSize: CGFloat = 9
    private static let maxFontSize: CGFloat = 24

    var fontSize: CGFloat {
        let saved = CGFloat(UserDefaults.standard.double(forKey: Self.fontSizeKey))
        return saved > 0 ? saved : Self.defaultFontSize
    }

    /// Name of the saved monospaced font. Empty/nil means "use the system
    /// monospaced font" (the original default).
    var fontName: String? {
        UserDefaults.standard.string(forKey: Self.fontNameKey)
    }

    /// Cache resolved NSFonts. NSFontDescriptor + NSFontManager lookups are not
    /// free, and `terminal(for:)` asks for the font 2–3 times per spawn (init,
    /// resolve-default-family, etc). Re-spawning a fresh terminal hit the font
    /// path repeatedly — cache by (name, size) so the second spawn pays nothing.
    private var fontCache: [String: NSFont] = [:]

    private func fontCacheKey(name: String, size: CGFloat) -> String {
        "\(name)|\(size)"
    }

    /// Resolve the user's chosen font. If the user hasn't picked one
    /// explicitly, prefer Google Sans Mono / Google Sans Code (when
    /// installed), then fall back to the system monospaced font.
    func currentFont(size: CGFloat) -> NSFont {
        let chosen = (fontName?.isEmpty == false) ? fontName! : ""
        let key = fontCacheKey(name: chosen, size: size)
        if let cached = fontCache[key] { return cached }

        let resolved: NSFont
        if !chosen.isEmpty, let font = Self.resolveFont(name: chosen, size: size) {
            resolved = font
        } else if let candidate = Self.preferredDefaultFontFamilies
            .lazy.compactMap({ Self.resolveFont(name: $0, size: size) }).first {
            resolved = candidate
        } else {
            resolved = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        }
        fontCache[key] = resolved
        return resolved
    }

    /// Invalidate font cache when the user changes the chosen font or sizes
    /// the terminal up/down. Called from the font/size mutators below.
    private func invalidateFontCache() {
        fontCache.removeAll(keepingCapacity: true)
    }

    /// Try a family name first (works for any installed weight) and fall
    /// back to PostScript name lookup (NSFont(name:size:)).
    private static func resolveFont(name: String, size: CGFloat) -> NSFont? {
        let descriptor = NSFontDescriptor(fontAttributes: [.family: name])
        if let font = NSFont(descriptor: descriptor, size: size) {
            // NSFont(descriptor:) returns a fallback if the family isn't
            // installed, so verify the family name actually matches.
            if (font.familyName ?? "").caseInsensitiveCompare(name) == .orderedSame {
                return font
            }
        }
        return NSFont(name: name, size: size)
    }

    /// Default-font preference chain. First match wins. Add to this list to
    /// expand auto-detection without changing the lookup logic.
    private static let preferredDefaultFontFamilies: [String] = [
        "Google Sans Mono",
        "Google Sans Code",
        "GoogleSansMono",
        "GoogleSansCode"
    ]

    /// Returns the family name actually being used right now (after the
    /// preference chain resolves), so the picker can show it.
    var resolvedDefaultFontFamily: String {
        let font = currentFont(size: fontSize)
        return font.familyName ?? Self.systemFontLabel
    }

    /// All monospaced font families currently installed on the system,
    /// alphabetically sorted. Used to populate the font picker.
    static func availableMonospacedFontFamilies() -> [String] {
        let manager = NSFontManager.shared
        let traits: NSFontTraitMask = .fixedPitchFontMask
        let families = manager.availableFontFamilies.filter { family in
            guard let members = manager.availableMembers(ofFontFamily: family) else { return false }
            return members.contains { member in
                if let mask = (member[3] as? NSNumber)?.uintValue {
                    return (mask & UInt(traits.rawValue)) != 0
                }
                return false
            }
        }
        return families.sorted(by: { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })
    }

    /// Built-in label for the system default font row.
    static let systemFontLabel = "System Mono"

    private(set) var terminals: [UUID: LocalProcessTerminalView] = [:]
    private var agentOverrides: [UUID: TerminalLaunchRequest] = [:]

    /// Warm shells are reserved for ordinary terminals. Managed agents start
    /// directly in a fresh PTY so their exit cannot expose queued prompts to
    /// an interactive shell.
    private var warmPool: [ClickThroughTerminalView] = []
    /// Coalesces refill scheduling: at most one deferred fill tick pending.
    private var warmFillScheduled = false
    /// Delay before each pool-fill spawn so it doesn't compete with the
    /// foreground spawn that just happened for CPU and main-thread time.
    private static let warmFillDelay: TimeInterval = 0.25

    func terminal(for sessionId: UUID, workingDirectory: String, launchClaude: Bool = true, customCommand: String? = nil, config: ProjectConfig?, conversation: ExternalConversationReference? = nil) -> LocalProcessTerminalView {
        if let existing = terminals[sessionId] {
            return existing
        }

        SessionStore.shared.capturePreviousOutput(for: sessionId)
        let openState = Self.signposter.beginInterval("OpenTerminal", id: Self.signposter.makeSignpostID())
        defer { Self.signposter.endInterval("OpenTerminal", openState) }

        let command = customCommand ?? config?.command
        let explicitRequest = conversation.map(TerminalLaunchRequest.conversation) ?? agentOverrides[sessionId] ?? command.flatMap(TerminalLaunchRequest.parse)
        if explicitRequest == nil, !launchClaude, config?.shell == nil,
           let warm = claimWarmTerminal(for: sessionId, workingDirectory: workingDirectory,
                                        customCommand: customCommand,
                                        configCommand: config?.command, env: config?.env) {
            return warm
        }

        let terminal = ClickThroughTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 460))
        terminal.sessionId = sessionId
        terminal.processDelegate = self
        terminal.setWorkingDirectory(workingDirectory)
        terminal.optionAsMetaKey = false
        terminal.terminal.changeScrollback(10_000)
        terminal.font = currentFont(size: fontSize)
        applyTheme(to: terminal)
        terminals[sessionId] = terminal
        terminal.beginInitialization()
        let shell = config?.shell ?? ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let extraEnvironment = config?.env
        let preferredAgent = ProjectAgentPreference(storedValue: UserDefaults.standard.string(forKey: ProjectAgentPreference.defaultsKey))
        let modelPreferences = AgentModelPreference.load(from: UserDefaults.standard.data(forKey: AgentModelPreference.defaultsKey))
        DispatchQueue.global(qos: .userInitiated).async {
            var request = explicitRequest
            if request == nil, command == nil, launchClaude {
                let command = preferredAgent.launchCommand(
                    hasClaudeMd: FileManager.default.fileExists(atPath: (workingDirectory as NSString).appendingPathComponent("CLAUDE.md")),
                    hasAgentsMd: FileManager.default.fileExists(atPath: (workingDirectory as NSString).appendingPathComponent("AGENTS.md")))
                if let command, let provider = AgentProvider.defaultLaunch(for: command) {
                    let configured = modelPreferences[provider]?.command(command, for: provider, resuming: false) ?? command
                    request = TerminalLaunchRequest.parse(configured)
                }
            }
            let selectedRequest = request
            let resolved = selectedRequest.map { request in
                Result { try ResolvedTerminalLaunch.resolve(request, shell: shell, directory: workingDirectory,
                                                           extraEnvironment: extraEnvironment) }
            }
            DispatchQueue.main.async {
                guard self.terminals[sessionId] === terminal else { return }
                if let selectedRequest, let resolved {
                    if case .managed(let request) = selectedRequest { terminal.prepareManagedAgent(request) }
                    switch resolved {
                    case .success(let launch):
                        terminal.resolvedAgentLaunch = launch.managed
                        terminal.startProcess(executable: launch.executable, args: launch.arguments,
                                              environment: launch.environment, execName: selectedRequest.provider.executableName,
                                              currentDirectory: workingDirectory)
                        terminal.updateAgentQueueState()
                    case .failure:
                        if conversation != nil {
                            self.destroyTerminal(for: sessionId, forgetAgent: true)
                            SessionStore.shared.conversationProcessTerminated(sessionId, error: L10n.shared.conversationUnavailable)
                        } else {
                            terminal.revealAfterFailedSpawn(message: "Agent could not start. Check its installation and reopen this tab.")
                            terminal.updateAgentQueueState()
                        }
                    }
                } else {
                    terminal.startProcess(executable: shell, args: ["--login"],
                                          environment: self.buildEnvironment(extra: extraEnvironment),
                                          execName: "-" + (shell as NSString).lastPathComponent,
                                          currentDirectory: workingDirectory)
                    self.sendPostSpawnCommand(to: terminal, workingDirectory: workingDirectory,
                                              customCommand: customCommand,
                                              configCommand: config?.command)
                }
            }
        }
        prepareWarmTerminal()
        return terminal
    }

    // MARK: - Warm terminal pool

    /// Sends the same post-startProcess command sequence used by the cold-spawn
    /// path so a claimed warm terminal lands in exactly the same state.
    private func sendPostSpawnCommand(
        to terminal: ClickThroughTerminalView,
        workingDirectory: String,
        customCommand: String?,
        configCommand: String?
    ) {
        let escapedDir = shellEscape(workingDirectory)
        if let cmd = customCommand {
            terminal.send(txt: "cd \(escapedDir) && clear && \(cmd)\r")
        } else if let cmd = configCommand {
            terminal.send(txt: "cd \(escapedDir) && clear && \(cmd)\r")
        } else {
            terminal.send(txt: "cd \(escapedDir) && clear\r")
        }
    }

    /// If a warm terminal exists and the caller didn't request env overrides we
    /// can't apply post-startProcess, hand it off. Returns nil to let the caller
    /// fall back to a fresh spawn.
    private func claimWarmTerminal(
        for sessionId: UUID,
        workingDirectory: String,
        customCommand: String?,
        configCommand: String?,
        env: [String: String]?
    ) -> LocalProcessTerminalView? {
        // .notchy.json `env` values can't be injected into an already-running
        // shell after the fact — environment is established at process exec.
        // Skip the warm path in that case so the user actually gets their env.
        guard env == nil || env?.isEmpty == true else { return nil }
        purgeDeadWarmTerminals()
        guard let warmIndex = WarmPoolPolicy.claimIndex(aliveFlags: warmPool.map { $0.process?.running == true }) else { return nil }
        let warm = warmPool.remove(at: warmIndex)

        warm.sessionId = sessionId
        warm.processDelegate = self
        warm.setWorkingDirectory(workingDirectory)
        // Font/theme may have changed since this terminal was warmed up.
        warm.font = currentFont(size: fontSize)
        applyTheme(to: warm)

        // The warm terminal is still hidden from a previous `isInitializing`
        // run; reset the gate so the cd+clear from this claim reveals it.
        warm.beginInitialization()

        sendPostSpawnCommand(
            to: warm,
            workingDirectory: workingDirectory,
            customCommand: customCommand,
            configCommand: configCommand
        )

        terminals[sessionId] = warm
        // Re-arm the pool for the next open.
        prepareWarmTerminal()
        return warm
    }

    /// Spawn idle terminals in $HOME with the default shell (up to
    /// `WarmPoolPolicy.capacity`) so the next `terminal(for:)` call that
    /// doesn't need a custom shell can skip the fork + exec cost. Fills at
    /// most one shell per tick, chained until capacity is reached.
    func prepareWarmTerminal() {
        scheduleWarmFill()
    }

    private func scheduleWarmFill() {
        guard !warmFillScheduled,
              WarmPoolPolicy.deficit(liveCount: warmPool.count, inFlight: 0) > 0 else { return }
        warmFillScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.warmFillDelay) { [weak self] in
            guard let self else { return }
            self.warmFillScheduled = false
            self.spawnOneWarmIfNeeded()
            // Chain remaining fills one per tick so concurrent forks don't
            // fight each other or the foreground spawn for CPU.
            self.scheduleWarmFill()
        }
    }

    private func spawnOneWarmIfNeeded() {
        purgeDeadWarmTerminals()
        guard WarmPoolPolicy.deficit(liveCount: warmPool.count, inFlight: 0) > 0 else { return }
        warmPool.append(makeWarmTerminal())
    }

    private func makeWarmTerminal() -> ClickThroughTerminalView {
        let fillState = Self.signposter.beginInterval("WarmFill", id: Self.signposter.makeSignpostID())
        defer { Self.signposter.endInterval("WarmFill", fillState) }
        let home = NSHomeDirectory()
        let terminal = ClickThroughTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 460))
        terminal.processDelegate = self
        terminal.setWorkingDirectory(home)
        terminal.optionAsMetaKey = false
        terminal.terminal.changeScrollback(10_000)
        terminal.font = currentFont(size: fontSize)
        applyTheme(to: terminal)

        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let environment = buildEnvironment()
        terminal.startProcess(
            executable: shell,
            args: ["--login"],
            environment: environment,
            execName: "-" + (shell as NSString).lastPathComponent
        )
        terminal.beginInitialization()
        return terminal
    }

    /// Drops pool entries whose shell already exited so claims never hand off
    /// a dead terminal and deficits are computed against live shells only.
    private func purgeDeadWarmTerminals() {
        let aliveFlags = warmPool.map { $0.process?.running == true }
        for index in WarmPoolPolicy.deadIndices(aliveFlags: aliveFlags).reversed() {
            let dead = warmPool.remove(at: index)
            dead.removeFromSuperview()
        }
    }

    // MARK: - LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        (source.terminalDelegate as? TerminalSecurityDelegate)?.requestOpenLink(source: source, link: link, params: params)
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let dir = directory,
              let terminal = source as? ClickThroughTerminalView,
              let sessionId = terminal.sessionId else { return }
        terminal.directoryUpdates.enqueue(dir)
        validatePendingDirectory(for: terminal, paneId: sessionId)
    }

    private func validatePendingDirectory(for terminal: ClickThroughTerminalView, paneId: UUID) {
        guard let request = terminal.directoryUpdates.begin() else { return }
        Task { [weak terminal] in
            let path = await Task.detached(priority: .utility) { Self.validateOSC7Directory(request.raw) }.value
            guard let terminal, self.terminals[paneId] === terminal else { return }
            let current = terminal.directoryUpdates.finish(request.id)
            if current, let path {
                terminal.setWorkingDirectory(path)
                SessionStore.shared.updateWorkingDirectory(paneId, directory: path)
            }
            validatePendingDirectory(for: terminal, paneId: paneId)
        }
    }

    private nonisolated static func validateOSC7Directory(_ raw: String) -> String? {
        guard let candidate = ShellSafety.osc7Path(from: raw, localHostNames: Self.localHostNames()) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return candidate
    }

    /// All known names this machine answers to, lowercased. `Host.current()`
    /// surfaces the friendly localized name, the .local Bonjour name, and
    /// any custom hostnames — different shells/OSC emitters pick different
    /// ones, so we compare against the full set.
    private nonisolated static func localHostNames() -> Set<String> {
        var names: Set<String> = []
        let host = Host.current()
        for name in host.names {
            names.insert(name.lowercased())
            // Also accept the bare prefix without ".local" since some
            // shells strip it.
            if name.hasSuffix(".local") {
                names.insert(String(name.dropLast(".local".count)).lowercased())
            }
        }
        if let localized = host.localizedName?.lowercased() {
            names.insert(localized)
            // Friendly name often has spaces ("MacBook Air de Eduardo");
            // shells emit the hyphenated form. Add both.
            names.insert(localized.replacingOccurrences(of: " ", with: "-"))
        }
        return names
    }

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        guard let view = source as? ClickThroughTerminalView else { return }

        // A pooled warm terminal's shell died (e.g. a failing login
        // script). Drop it; the pool re-arms on the next spawn. Don't re-warm
        // here — a shell that always exits would spin.
        if let poolIndex = warmPool.firstIndex(where: { $0 === view }) {
            warmPool.remove(at: poolIndex)
            view.removeFromSuperview()
            return
        }

        // An active pane's shell exited (`exit`, or a crash). Clear the stale
        // terminal so a later reselect respawns a fresh shell, and reset status
        // so the tab/notch don't keep showing a frozen spinner. The status write
        // no-ops for sleeping sessions (guarded in updateTerminalStatus).
        guard let paneId = view.sessionId, terminals[paneId] === view else { return }
        SessionStore.shared.clearPaneNotification(paneId)
        SessionStore.shared.agentDidStop(paneId, instanceId: view.agentInstanceId)
        terminals.removeValue(forKey: paneId)
        if view.isInitializing {
            view.revealAfterFailedSpawn(
                message: "Process exited \(exitCode.map { "with code \($0)" } ?? "before starting"). Check .notchy.json or reopen this tab."
            )
        }
        Task { @MainActor in
            guard self.terminals[paneId] == nil else { return }
            SessionStore.shared.terminalDidExit(paneId)
            SessionStore.shared.conversationProcessTerminated(paneId)
        }
    }

    func increaseFontSize() { changeFontSize(by: 1) }
    func decreaseFontSize() { changeFontSize(by: -1) }
    func resetFontSize() { setFontSize(Self.defaultFontSize) }

    private func changeFontSize(by delta: CGFloat) {
        setFontSize(fontSize + delta)
    }

    private func setFontSize(_ size: CGFloat) {
        let clamped = max(Self.minFontSize, min(Self.maxFontSize, size))
        UserDefaults.standard.set(Double(clamped), forKey: Self.fontSizeKey)
        invalidateFontCache()
        let font = currentFont(size: clamped)
        for terminal in terminals.values {
            terminal.font = font
        }
    }

    /// Persist a new font family name and apply it to every open terminal.
    /// Pass nil (or empty string) to revert to the system monospaced font.
    func setFontName(_ name: String?) {
        if let name, !name.isEmpty {
            UserDefaults.standard.set(name, forKey: Self.fontNameKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.fontNameKey)
        }
        invalidateFontCache()
        let font = currentFont(size: fontSize)
        for terminal in terminals.values {
            terminal.font = font
        }
    }

    func insertDictation(_ text: String, paneId: UUID, instanceId: UUID) -> Bool {
        guard let view = terminals[paneId] as? ClickThroughTerminalView, view.agentInstanceId == instanceId,
              SessionStore.shared.activeSession?.focusedPaneId == paneId else { return false }
        return view.insertDictatedText(text)
    }

    func sendCommand(to paneId: UUID, command: String) {
        guard let terminal = terminals[paneId] else { return }
        terminal.send(txt: "\(command)\r")
    }

    func focusTerminal(for paneId: UUID) {
        guard let terminal = terminals[paneId] else { return }
        terminal.window?.makeFirstResponder(terminal)
    }

    func stopTarget(for paneId: UUID) -> TerminalStopTarget {
        guard let terminal = terminals[paneId] else {
            return TerminalStopTarget(paneId: paneId, instanceId: nil, activity: .stopped)
        }
        guard let view = terminal as? ClickThroughTerminalView else {
            return TerminalStopTarget(paneId: paneId, instanceId: nil, activity: .unknown)
        }
        return TerminalStopTarget(paneId: paneId, instanceId: view.agentInstanceId,
                                  activity: AgentProcessProbe.activity(pid: view.process.shellPid,
                                    descriptor: view.process.childfd, running: view.process.running))
    }

    func terminalInstance(for paneId: UUID) -> UUID? {
        guard let terminal = terminals[paneId] as? ClickThroughTerminalView,
              terminal.process.running else { return nil }
        return terminal.agentInstanceId
    }

    func managedAgentInstance(for paneId: UUID) -> UUID? {
        guard let terminal = terminals[paneId] as? ClickThroughTerminalView,
              terminal.managedAgentRequest != nil else { return nil }
        return terminal.agentInstanceId
    }

    func agentEndpoint(for paneId: UUID) -> AgentQueueEndpoint? {
        (terminals[paneId] as? ClickThroughTerminalView)?.agentQueueEndpoint()
    }

    func visibleClaudeQuotaText(for paneId: UUID) -> String? {
        guard let view = terminals[paneId] as? ClickThroughTerminalView,
              AgentProcessProbe.owner(pid: view.process.shellPid, descriptor: view.process.childfd,
                                      running: view.process.running).provider == .claude,
              !view.canScroll || view.scrollPosition >= 1 else { return nil }
        let terminal = view.getTerminal()
        return (max(0, terminal.rows - 40)..<terminal.rows).compactMap {
            terminal.getLine(row: $0)?.translateToString(trimRight: true)
        }.joined(separator: "\n")
    }

    func promptBuffer(for paneId: UUID) -> (Data, Int, Int, UUID)? {
        guard let view = terminals[paneId] as? ClickThroughTerminalView else { return nil }
        let terminal = view.getTerminal()
        guard !terminal.isCurrentBufferAlternate else { return nil }
        return (terminal.getBufferAsData(), terminal.rows, terminal.getCursorLocation().y, view.agentInstanceId)
    }

    func jumpToPrompt(_ turn: TerminalPromptTurn, fingerprint: Int, paneId: UUID, instanceId: UUID) -> Bool {
        guard let view = terminals[paneId] as? ClickThroughTerminalView, view.agentInstanceId == instanceId,
              let (data, rows, cursor, _) = promptBuffer(for: paneId) else { return false }
        let current = TerminalPromptNavigation.scan(data, visibleRows: rows, cursorY: cursor)
        guard let row = TerminalPromptNavigation.target(turn, originalFingerprint: fingerprint, current: current, visibleRows: rows) else { return false }
        view.scrollTo(row: row)
        return true
    }

    func sendQueuedPrompt(to paneId: UUID, instanceId: UUID, packet: String) -> Bool {
        guard let terminal = terminals[paneId] as? ClickThroughTerminalView else { return false }
        return terminal.sendAgentPrompt(packet: packet, instanceId: instanceId)
    }

    func cancelAgentOperation(to paneId: UUID, instanceId: UUID) {
        _ = (terminals[paneId] as? ClickThroughTerminalView)?.cancelAgentOperation(instanceId: instanceId)
    }

    func canReplaceWithAgent(_ paneId: UUID) -> Bool {
        guard let terminal = terminals[paneId] as? ClickThroughTerminalView else { return true }
        if terminal.managedAgentRequest != nil {
            return terminal.agentQueueEndpoint()?.canSend == true || !terminal.process.running
        }
        return AgentProcessProbe.foregroundShell(pid: terminal.process.shellPid, descriptor: terminal.process.childfd)
    }

    func setAgent(_ request: TerminalLaunchRequest, for paneId: UUID) {
        destroyTerminal(for: paneId)
        agentOverrides[paneId] = request
    }

    func destroyTerminal(for paneId: UUID, forgetAgent: Bool = false) {
        SessionStore.shared.clearPreviousOutput(for: paneId)
        SessionStore.shared.clearImageAttachment(paneId)
        SessionStore.shared.clearPaneNotification(paneId)
        if forgetAgent { agentOverrides.removeValue(forKey: paneId) }
        if let terminal = terminals.removeValue(forKey: paneId) as? ClickThroughTerminalView {
            SessionStore.shared.agentDidStop(paneId, instanceId: terminal.agentInstanceId)
            terminal.sessionId = nil
            terminal.process.terminate()
            terminal.removeFromSuperview()
        }
        SessionStore.shared.paneCompletionInfo.removeValue(forKey: paneId)
    }

    private func buildEnvironment(extra: [String: String]? = nil) -> [String] {
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["TERM_PROGRAM"] = "Apple_Terminal"
        if let extra {
            for (key, value) in extra where ShellSafety.isSafeEnvKey(key) {
                env[key] = value
            }
        }
        return env.map { "\($0.key)=\($0.value)" }
    }

    private func shellEscape(_ path: String) -> String {
        ShellSafety.escape(path)
    }

    // MARK: - .notchy.json security gates

    private nonisolated static func isAllowedShell(_ path: String) -> Bool {
        guard ShellSafety.isAllowedShellPath(path) else { return false }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    /// Defense-in-depth filter applied AFTER `ProjectTrustStore.loadTrustedConfig`
    /// has gated user trust. Even a trusted project cannot escalate via
    /// `DYLD_INSERT_LIBRARIES`-style env vars or a shell binary outside the
    /// standard system directories.
    nonisolated static func sanitizeConfig(_ config: ProjectConfig?) -> ProjectConfig? {
        guard let config else { return nil }

        var safeShell: String? = nil
        if let proposedShell = config.shell {
            if Self.isAllowedShell(proposedShell) {
                safeShell = proposedShell
            } else {
                NSLog("Notchly: rejecting .notchy.json shell \(proposedShell) — not in allowed directories")
            }
        }

        let filteredEnv = config.env?.filter { ShellSafety.isSafeEnvKey($0.key) }

        return ProjectConfig(
            shell: safeShell,
            command: config.command,
            env: filteredEnv
        )
    }

    // MARK: - GPU (Metal) rendering

    /// Latches on after `setUseMetal` throws once — see `GPURenderPolicy`.
    private var gpuRendererFailed = false

    /// Whether the user has GPU rendering enabled (defaults to on).
    var useGPURenderer: Bool {
        GPURenderPolicy.shouldUseGPU(
            stored: UserDefaults.standard.object(forKey: GPURenderPolicy.defaultsKey)
        )
    }

    /// Switches the renderer for every live terminal and persists the choice.
    func setUseGPURenderer(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: GPURenderPolicy.defaultsKey)
        if enabled { gpuRendererFailed = false }
        for terminal in terminals.values {
            applyGPURenderer(to: terminal)
        }
        for terminal in warmPool {
            applyGPURenderer(to: terminal)
        }
    }

    /// Applies the current GPU preference to one terminal.
    ///
    /// SwiftTerm builds its `MTKView` against the view's current geometry, so
    /// this must run once the terminal is in a window and sized — calling it on
    /// a zero-sized, window-less view yields a renderer that never draws.
    /// `TerminalSessionView` invokes it right after attaching.
    ///
    /// Takes the SwiftTerm base type: `setUseMetal` is declared on
    /// `TerminalView`, and `terminals` stores `LocalProcessTerminalView`.
    func applyGPURenderer(to terminal: LocalProcessTerminalView) {
        let wanted = GPURenderPolicy.shouldAttempt(
            userEnabled: useGPURenderer,
            previouslyFailed: gpuRendererFailed
        )
        guard terminal.isUsingMetalRenderer != wanted else { return }
        do {
            try terminal.setUseMetal(wanted)
        } catch {
            // Not fatal: the view stays on the CoreGraphics path, which is
            // always available. Latch so later spawns skip the failing setup.
            if wanted { gpuRendererFailed = true }
            NSLog("Notchly: GPU renderer unavailable, using CoreGraphics: \(error)")
        }
    }

    // MARK: - Theme

    var currentThemeId: String {
        UserDefaults.standard.string(forKey: Self.themeKey) ?? "default"
    }

    var currentTheme: TerminalTheme {
        TerminalTheme.theme(forId: currentThemeId)
    }

    /// The panel's translucency is split across two stacked layers — the
    /// SwiftUI theme tint below and the terminal's per-cell fills above —
    /// each at 1−√(1−opacity) so the composite matches the user's setting.
    /// The cell fills matter for text quality: SwiftTerm hard-enables font
    /// smoothing per glyph, and glyphs rasterized against a clear context
    /// get noisy fringed edges; a real fill color in the same context keeps
    /// them clean. At opacity 1 this resolves to the fully opaque theme
    /// background (crispest possible rendering).
    static func layeredPanelAlpha() -> CGFloat {
        let stored = UserDefaults.standard.object(forKey: "panelOpacity") as? Double
        let opacity = min(max(stored ?? 1.0, 0.5), 1.0)
        return CGFloat(1 - (1 - opacity).squareRoot())
    }

    private func applyTheme(to terminal: LocalProcessTerminalView) {
        let theme = currentTheme
        let alpha = Self.layeredPanelAlpha()
        if alpha >= 1 {
            terminal.nativeBackgroundColor = theme.background
            terminal.layer?.backgroundColor = theme.background.cgColor
        } else {
            terminal.nativeBackgroundColor = theme.background.withAlphaComponent(alpha)
            // Keep the CALayer clear: SwiftTerm's setter never updates it, and
            // a colored layer would add a third composite on top of the fills.
            terminal.layer?.backgroundColor = NSColor.clear.cgColor
        }
        terminal.nativeForegroundColor = theme.foreground
        terminal.caretColor = theme.cursor
        terminal.selectedTextBackgroundColor = theme.selection
        terminal.installColors(theme.swiftTermColors())
    }

    /// Re-applies theme backgrounds when the transparency slider moves.
    func refreshPanelOpacity() {
        for terminal in terminals.values {
            applyTheme(to: terminal)
            terminal.setNeedsDisplay(terminal.bounds)
        }
    }

    func setTheme(_ themeId: String) {
        UserDefaults.standard.set(themeId, forKey: Self.themeKey)
        let theme = TerminalTheme.theme(forId: themeId)
        for terminal in terminals.values {
            applyTheme(to: terminal)
            terminal.setNeedsDisplay(terminal.bounds)
        }
        Task { @MainActor in
            SessionStore.shared.currentTheme = theme
        }
    }
}
