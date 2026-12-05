import AppKit
import SwiftUI

/// An invisible window that sits behind the notch area.
/// When the mouse hovers over the notch or any additional hover rect, it fires a callback to show the main panel.
/// Expands downward with a bounce animation when any session is working.
class NotchWindow: NSPanel {
    private var mouseMonitor: Any?
    private var screenObserver: Any?
    private var statusObserver: Any?
    /// Cached result of `NSScreen.builtIn` — resolving it scans every screen and
    /// calls `CGDisplayIsBuiltin` per display, too expensive to redo on every
    /// mouse-move and every proximity event. Refreshed only when the screen
    /// configuration actually changes (see `observeScreenChanges`).
    private var cachedBuiltInScreen: NSScreen?
    /// Single reusable display-link driver for the expand/collapse animations.
    private let frameAnimator = DisplayLinkAnimator()
    var onHover: (() -> Void)?
    /// Additional rects (in screen coordinates) that should also trigger hover.
    /// Each closure is called at check-time so the rect stays up-to-date.
    var additionalHoverRects: [() -> NSRect] = []
    /// Closure to check if the main panel is currently visible.
    /// When the panel is visible, the notch stays in hover-grown size.
    var isPanelVisible: (() -> Bool)?

    /// Detected notch dimensions (updated on screen change).
    private var notchWidth: CGFloat = 180
    private var notchHeight: CGFloat = 37

    /// Whether the notch is currently expanded (wider, for working state)
    private var isExpanded = false

    /// Debounce timer for collapsing — prevents rapid expand/collapse cycling
    /// when terminal status flickers between .working and .idle.
    private var collapseDebounceTimer: Timer?

    /// Whether the mouse is currently hovering over the notch
    private var isHovered = false
    /// The pill-shaped background view shown when expanded
    private let pillView = NotchPillView()

    /// SwiftUI content overlay shown inside the pill when expanded
    private var pillContentHost: NSHostingView<NotchPillContent>?

    init(onHover: @escaping () -> Void) {
        self.onHover = onHover

        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )

        isFloatingPanel = true
        level = .statusBar
        backgroundColor = .clear
        hasShadow = false
        isOpaque = false
        animationBehavior = .none
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        ignoresMouseEvents = false
        alphaValue = 1

        // Set up the pill view (always visible)
        if let cv = contentView {
            pillView.frame = cv.bounds
            pillView.autoresizingMask = [.width, .height]
            pillView.alphaValue = 1
            cv.addSubview(pillView)
            cv.wantsLayer = true
            cv.layer?.masksToBounds = false

            // SwiftUI content overlay inside the pill
            let hostView = NSHostingView(rootView: NotchPillContent())
            hostView.frame = cv.bounds
            hostView.autoresizingMask = [.width, .height]
            hostView.alphaValue = 1
            hostView.wantsLayer = true
            hostView.layer?.backgroundColor = .clear
            cv.addSubview(hostView)
            pillContentHost = hostView
        }

        // Accept file drags so hovering a dragged file over the notch opens the panel
        registerForDraggedTypes([.fileURL, .URL])

        detectNotchSize()
        positionAtNotch()
        orderFrontRegardless()
        setupTracking()
        observeScreenChanges()
        observeStatusChanges()
    }

    // MARK: - Drag destination (treat drag-over like hover)

    func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        onHover?()
        return .generic
    }

    func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        return .generic
    }

    func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        // We don't actually accept the drop — just trigger the hover
        return false
    }

    deinit {
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = statusObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Expand / Collapse

    private func observeStatusChanges() {
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NotchyNotchStatusChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            if !(self?.isExpanded ?? false) {
                self?.updateExpansionState()
            }
            else {
                self?.collapseDebounceTimer?.invalidate()
                self?.collapseDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { [weak self] _ in
                    guard let self, self.isExpanded else { return }
                    self.collapseDebounceTimer = nil
                    self.updateExpansionState()
                }
            }
        }
    }

    private func updateExpansionState() {
        let shouldExpand = NotchDisplayState.current != .idle

        if shouldExpand && !isExpanded {
            collapseDebounceTimer?.invalidate()
            collapseDebounceTimer = nil
            expandWithBounce()
        } else if !shouldExpand && isExpanded {
            // Debounce collapse to avoid rapid cycling when terminal status
            // flickers between .working and .idle during transitions.
            guard collapseDebounceTimer == nil else { return }
            collapseDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
                guard let self else { return }
                self.collapseDebounceTimer = nil
                // Re-check — state may have changed during the debounce
                if NotchDisplayState.current == .idle && self.isExpanded {
                    self.collapse()
                }
            }
        } else if shouldExpand && isExpanded {
            // Still expanded and should be — cancel any pending collapse
            collapseDebounceTimer?.invalidate()
            collapseDebounceTimer = nil
        }
    }

    private func expandWithBounce() {
        isExpanded = true
        guard let screen = NSScreen.builtIn else { return }
        let screenFrame = screen.frame

        let targetWidth: CGFloat = notchWidth + 50
        var targetFrame = NSRect(
            x: screenFrame.midX - targetWidth / 2,
            y: screenFrame.maxY - notchHeight,
            width: targetWidth,
            height: notchHeight
        )
        if isHovered {
            targetFrame = applyHoverGrow(to: targetFrame)
        }

        // Show pill view and content
        pillView.alphaValue = 1
        pillContentHost?.alphaValue = 1

        // Bounce animation using display link
        let startFrame = frame
        let startTime = CACurrentMediaTime()
        let duration: Double = 0.5

        frameAnimator.start { [weak self] in
            guard let self else { return false }
            let elapsed = CACurrentMediaTime() - startTime
            let t = min(elapsed / duration, 1.0)

            // Spring/bounce curve
            let bounce = Self.bounceEase(t)

            let currentX = startFrame.origin.x + (targetFrame.origin.x - startFrame.origin.x) * bounce
            let currentWidth = startFrame.width + (targetFrame.width - startFrame.width) * bounce

            DispatchQueue.main.async {
                self.setFrame(
                    NSRect(x: currentX, y: targetFrame.origin.y, width: currentWidth, height: targetFrame.height),
                    display: true
                )
            }
            return t < 1.0
        }
    }

    private func collapse() {
        isExpanded = false

        // Fade out the status content but keep the pill visible
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            self.pillContentHost?.animator().alphaValue = 0
        }

        guard let screen = NSScreen.builtIn else { return }
        let screenFrame = screen.frame

        var targetFrame = NSRect(
            x: screenFrame.midX - notchWidth / 2,
            y: screenFrame.maxY - notchHeight,
            width: notchWidth,
            height: notchHeight
        )
        if isHovered {
            targetFrame = applyHoverGrow(to: targetFrame)
        }

        let startFrame = frame
        let startTime = CACurrentMediaTime()
        let duration: Double = 0.3

        frameAnimator.start { [weak self] in
            guard let self else { return false }
            let elapsed = CACurrentMediaTime() - startTime
            let t = min(elapsed / duration, 1.0)

            // Ease out
            let ease = 1.0 - pow(1.0 - t, 3.0)

            let currentX = startFrame.origin.x + (targetFrame.origin.x - startFrame.origin.x) * ease
            let currentWidth = startFrame.width + (targetFrame.width - startFrame.width) * ease

            DispatchQueue.main.async {
                self.setFrame(
                    NSRect(x: currentX, y: targetFrame.origin.y, width: currentWidth, height: targetFrame.height),
                    display: true
                )
                if t >= 1.0 {
                    // Show the idle content once collapse animation finishes
                    self.pillContentHost?.alphaValue = 1
                }
            }
            return t < 1.0
        }
    }

    /// Spring / bounce easing — overshoots slightly then settles. Tuned for
    /// a snappier feel than the original (higher frequency, more damping).
    private static func bounceEase(_ t: Double) -> Double {
        let omega = 14.0  // frequency
        let zeta = 0.55   // damping
        return 1.0 - exp(-zeta * omega * t) * cos(sqrt(1.0 - zeta * zeta) * omega * t)
    }

    // MARK: - Notch size detection

    private func detectNotchSize() {
        guard let screen = NSScreen.builtIn else { return }

        if #available(macOS 12.0, *),
           let left = screen.auxiliaryTopLeftArea,
           let right = screen.auxiliaryTopRightArea {
            // Notch spans the gap between the two auxiliary areas
            notchWidth = right.minX - left.maxX
            notchHeight = screen.frame.maxY - min(left.minY, right.minY)
        } else {
            // No notch (external display, older Mac) — hug the pill content
            // instead of a wide fixed bar with a big empty middle.
            let menuBarHeight = screen.frame.maxY - screen.visibleFrame.maxY
            notchWidth = 100
            notchHeight = max(menuBarHeight, 25)
        }
    }

    // MARK: - Positioning

    private func positionAtNotch() {
        guard let screen = NSScreen.builtIn else { return }
        // A reposition (launch, display change) cancels any in-flight
        // animation, which would otherwise keep snapping back to stale
        // screen coordinates.
        frameAnimator.stop()
        let screenFrame = screen.frame
        let x = screenFrame.midX - notchWidth / 2
        let y = screenFrame.maxY - notchHeight
        setFrame(NSRect(x: x, y: y, width: notchWidth, height: notchHeight), display: true)
    }

    // MARK: - Mouse tracking

    private func setupTracking() {
        // Proximity detection is event-driven: a global mouse-moved monitor
        // does one cheap bounds check per movement event and costs nothing
        // while the machine is idle. (The previous 10 Hz poll woke the app
        // ~860k times a day whether or not anyone touched the trackpad.)
        // Tracking areas still provide fine-grained inside/outside detection
        // on the pill itself once the cursor is within the window.
        rebuildTrackingArea()
        installProximityMonitor()
    }

    private var notchTrackingArea: NSTrackingArea?

    private func rebuildTrackingArea() {
        guard let cv = contentView else { return }
        if let existing = notchTrackingArea {
            cv.removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: cv.bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        cv.addTrackingArea(area)
        notchTrackingArea = area
    }

    /// Watches for cursor movement system-wide so hover can trigger even when
    /// another app is frontmost. Mouse events need no Input Monitoring
    /// permission, and no events means no wakeups — strictly cheaper than any
    /// polling cadence. The handler is the same cheap threshold check the old
    /// timer ran.
    private func installProximityMonitor() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .otherMouseDragged]
        ) { [weak self] _ in
            self?.proximityTick()
        }
    }

    private func builtInScreen() -> NSScreen? {
        if let cached = cachedBuiltInScreen { return cached }
        let resolved = NSScreen.builtIn
        cachedBuiltInScreen = resolved
        return resolved
    }

    private func proximityTick() {
        guard let screen = builtInScreen() else { return }
        let mouse = NSEvent.mouseLocation
        // Only run the full hit-test when the cursor is near the top of the
        // built-in screen; otherwise nothing relevant could be happening.
        let topThreshold = screen.frame.maxY - notchHeight - 120
        if mouse.y < topThreshold && !isHovered { return }
        checkMouse()
    }

    override func mouseEntered(with event: NSEvent) {
        checkMouse()
    }

    override func mouseExited(with event: NSEvent) {
        checkMouse()
    }

    override func mouseMoved(with event: NSEvent) {
        checkMouse()
    }

    private func checkMouse() {
        let mouseLocation = NSEvent.mouseLocation

        // Check the notch area itself
        guard let screen = builtInScreen() else { return }
        let screenFrame = screen.frame
        let effectiveWidth = isExpanded ? notchWidth + 50 : notchWidth
        let notchRect = NSRect(
            x: screenFrame.midX - effectiveWidth / 2,
            y: screenFrame.maxY - notchHeight,
            width: effectiveWidth,
            height: notchHeight + 1  // +1 so the top screen edge (maxY) is inside the rect
        )

        let mouseInNotch = notchRect.contains(mouseLocation)
        let mouseInAdditional = additionalHoverRects.contains { $0().contains(mouseLocation) }

        if mouseInNotch || mouseInAdditional {
            if !isHovered {
                isHovered = true
                hoverGrow()
            }
            onHover?()
            return
        }

        if isHovered {
            // Keep hover-grown size while the panel is visible
            let panelShowing = isPanelVisible?() ?? false
            if !panelShowing {
                isHovered = false
                hoverShrink()
            }
        }
    }

    /// Called when the panel hides — forces the notch back to normal size.
    func endHover() {
        guard isHovered else { return }
        isHovered = false
        hoverShrink()
    }

    // MARK: - Hover grow / shrink

    private static let hoverGrowX: CGFloat = 0 + NotchPillView.earRadius * 2  // extra width for ear protrusions
    private static let hoverGrowY: CGFloat = 2

    /// Applies hover grow offset to any frame.
    private func applyHoverGrow(to rect: NSRect) -> NSRect {
        NSRect(
            x: rect.origin.x - Self.hoverGrowX / 2,
            y: rect.origin.y - Self.hoverGrowY,
            width: rect.width + Self.hoverGrowX,
            height: rect.height + Self.hoverGrowY
        )
    }

    private func hoverGrow() {
        // Manual input wins over an in-flight animation: without stopping it,
        // the next animation tick would overwrite this frame.
        frameAnimator.stop()
        pillView.isHovered = true
        pillContentHost?.rootView = NotchPillContent(isHovering: true)
        setFrame(applyHoverGrow(to: frame), display: true)
    }

    private func hoverShrink() {
        frameAnimator.stop()
        pillView.isHovered = false
        pillContentHost?.rootView = NotchPillContent(isHovering: false)
        guard let screen = NSScreen.builtIn else { return }
        let screenFrame = screen.frame
        let baseWidth = isExpanded ? notchWidth + 50 : notchWidth
        let targetFrame = NSRect(
            x: screenFrame.midX - baseWidth / 2,
            y: screenFrame.maxY - notchHeight,
            width: baseWidth,
            height: notchHeight
        )
        setFrame(targetFrame, display: true)
    }

    // MARK: - Observers

    private func observeScreenChanges() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // The built-in screen may have changed identity (clamshell,
            // hot-plug, mirror switch) — the cache must not survive it.
            self?.cachedBuiltInScreen = nil
            self?.detectNotchSize()
            self?.positionAtNotch()
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - NSScreen helper

extension NSScreen {
    /// Returns the built-in display (the one with the notch), or the main screen as fallback.
    static var builtIn: NSScreen? {
        screens.first { screen in
            let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
            return CGDisplayIsBuiltin(id) != 0
        } ?? main
    }
}

// MARK: - Notch pill background view

/// A view that draws a rounded pill shape extending below the notch.
/// When hovered, curved protrusions ("ears") appear at the bottom-left and bottom-right,
/// creating a smooth concave transition out from the notch body.
class NotchPillView: NSView {
    var isHovered: Bool = false {
        didSet {
            guard isHovered != oldValue else { return }
            needsDisplay = true
            needsLayout = true
        }
    }

    private let shapeLayer = CAShapeLayer()
    private let gradientLayer = CAGradientLayer()
    static let earRadius: CGFloat = 10

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.backgroundColor = .clear

        // Subtle vertical gradient — keeps the notch reading as black against
        // the menu bar but lifts it slightly so the pill has dimension.
        gradientLayer.colors = [
            NSColor(red: 0.04, green: 0.04, blue: 0.06, alpha: 1).cgColor,
            NSColor.black.cgColor
        ]
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
        // Mask the gradient with the pill shape so the bounds stay correct.
        shapeLayer.fillColor = NSColor.black.cgColor
        gradientLayer.mask = shapeLayer
        layer?.addSublayer(gradientLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        updateShape()
    }

    private func updateShape() {
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        let ear = Self.earRadius
        shapeLayer.frame = CGRect(x: 0, y: 0, width: w, height: h)
        gradientLayer.frame = CGRect(x: 0, y: 0, width: w, height: h)

        let path = CGMutablePath()

        if isHovered {
            // Main body is inset by ear on each side; ears fill the extra space
            let bodyLeft = ear
            let bodyRight = w - ear

            // Left ear tip (bottom-left corner of view)
            path.move(to: CGPoint(x: 0, y: 0))
            // Concave curve up into the main body's left edge
            path.addQuadCurve(
                to: CGPoint(x: bodyLeft, y: ear),
                control: CGPoint(x: bodyLeft , y: 0)
            )
            // Left edge up to top
            path.addLine(to: CGPoint(x: bodyLeft, y: h))
            // Top edge
            path.addLine(to: CGPoint(x: bodyRight, y: h))
            // Right edge down
            path.addLine(to: CGPoint(x: bodyRight, y: ear))
            // Concave curve out to right ear tip
            path.addQuadCurve(
                to: CGPoint(x: w, y: 0),
                control: CGPoint(x: bodyRight, y: 0)
            )
        } else {
            let cr: CGFloat = 9.5
            path.move(to: CGPoint(x: 0, y: h))
            path.addLine(to: CGPoint(x: w, y: h))
            path.addLine(to: CGPoint(x: w, y: cr))
            path.addQuadCurve(
                to: CGPoint(x: w - cr, y: 0),
                control: CGPoint(x: w, y: 0)
            )
            path.addLine(to: CGPoint(x: cr, y: 0))
            path.addQuadCurve(
                to: CGPoint(x: 0, y: cr),
                control: CGPoint(x: 0, y: 0)
            )
            path.closeSubpath()
        }

        shapeLayer.path = path
    }
}

// MARK: - Notch display state

enum NotchDisplayState: Equatable {
    case idle
    case working
    case waitingForInput
    case taskCompleted

    /// Hierarchy: .taskCompleted (always shown) > .waitingForInput > .working > .idle
    @MainActor static var current: NotchDisplayState {
        snapshot().state
    }

    /// Aggregate state + attention count in a single pass over the sessions.
    /// `terminalStatus` recomputes over paneStatuses on each access, so the
    /// pill computes this once per render instead of once per property access.
    @MainActor static func snapshot() -> (state: NotchDisplayState, attentionCount: Int) {
        var state = NotchDisplayState.idle
        var count = 0
        for session in SessionStore.shared.sessions {
            switch session.terminalStatus {
            case .taskCompleted:
                state = .taskCompleted
                count += 1
            case .waitingForInput:
                if state != .taskCompleted { state = .waitingForInput }
                count += 1
            case .working:
                if state == .idle { state = .working }
                count += 1
            default:
                break
            }
        }
        return (state, count)
    }
}

// MARK: - Notch pill SwiftUI content

struct NotchPillContent: View {
    var isHovering: Bool = false

    private var quickActions: some View {
        let store = SessionStore.shared
        let status = store.activeSession?.terminalStatus
        return HStack(spacing: 9) {
            Button { store.openAttentionCenter() } label: {
                Image(systemName: "eye.fill")
            }
            .help(L10n.shared.attentionCenter)
            .accessibilityLabel(L10n.shared.attentionCenter)
            .contextMenu {
                Button(L10n.shared.reviewInput) { if let id = store.activeSessionId { store.reviewWaitingPane(id) } }
                    .disabled(store.activeSession?.waitingPaneForReview == nil)
            }

            Button { store.cancelActiveTask() } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .disabled(status != .working && status != .waitingForInput)
            .help("Cancel")

            Button { store.copyLatestResult() } label: {
                Image(systemName: "doc.on.doc")
            }
            .disabled(store.activeSession?.lastCompletedSummary == nil)
            .help("Copy result")

            Button { store.openActiveProject() } label: {
                Image(systemName: "folder")
            }
            .disabled(store.activeSession == nil)
            .help("Open project")

            Button { store.createQuickSession() } label: {
                Image(systemName: "plus.circle")
            }
            .help("New terminal")
        }
        .buttonStyle(.plain)
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.white.opacity(0.9))
    }

    var body: some View {
        // Single pass over sessions per render; each property access would
        // otherwise re-scan the full session list.
        let (displayState, attentionCount) = NotchDisplayState.snapshot()
        ZStack {
            if isHovering {
                quickActions
            } else {
                HStack {
                if displayState == .idle {
                    Spacer()
                }

                BotFaceView(state: displayState)
                    .frame(width: 28, height: 20)

                if displayState == .idle {
                    Spacer()
                } else {
                    Spacer()

                    HStack(spacing: 2) {
                        switch displayState {
                        case .taskCompleted:
                            NotchyIcon(kind: .done, size: 16, tint: DS.Color.statusDone)
                                .transition(.scale.combined(with: .opacity))
                        case .waitingForInput:
                            NotchyIcon(kind: .waiting, size: 16, tint: DS.Color.statusWaiting)
                                .transition(.scale.combined(with: .opacity))
                        case .working:
                            NotchyIcon(kind: .working, size: 14, tint: DS.Color.statusWorking)
                                .transition(.scale.combined(with: .opacity))
                        case .idle:
                            EmptyView()
                        }

                        // Count badge: only when more than one session is active,
                        // so a single session shows just its status icon.
                        if attentionCount > 1 {
                            Text("\(attentionCount)")
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white.opacity(0.9))
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                }
            }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: displayState)
        .animation(.easeInOut(duration: 0.25), value: attentionCount)
        .padding(.horizontal, 12 + (isHovering ? NotchPillView.earRadius : 0))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.clear)
        .offset(y: isHovering ? -3 : -2)
        .onChange(of: displayState) {
            NotificationCenter.default.post(name: .NotchyNotchStatusChanged, object: nil)
        }
    }
}

// MARK: - CVDisplayLink wrapper for smooth animation

/// Drives a frame-by-frame animation callback on the display refresh rate.
///
/// One long-lived instance per window: `start(_:)` replaces any in-flight
/// handler, so successive animations never fight over the window frame.
/// The handler/running pair is guarded by a lock because the CoreVideo
/// callback fires on its own thread — the previous plain `Bool` flag was
/// an unsynchronized cross-thread write.
final class DisplayLinkAnimator {
    private var displayLink: CVDisplayLink?
    private let stateLock = NSLock()
    private var handler: (() -> Bool)?  // return true to keep running
    private var running = false
    /// Opaque pointer to the retained `self` reference handed to the CoreVideo
    /// callback. Kept so `stop()` can balance the retain even when the callback
    /// is never invoked (e.g. display sleep, external stop before first tick).
    private var retainedSelfPointer: UnsafeMutableRawPointer?

    /// Starts (or replaces) the current animation handler.
    func start(_ handler: @escaping () -> Bool) {
        stop()
        stateLock.lock()
        self.handler = handler
        running = true
        stateLock.unlock()

        CVDisplayLinkCreateWithActiveCGDisplays(&displayLink)
        guard let displayLink else {
            stateLock.lock()
            running = false
            self.handler = nil
            stateLock.unlock()
            return
        }

        let opaqueWrapper = Unmanaged.passRetained(self)
        retainedSelfPointer = opaqueWrapper.toOpaque()
        CVDisplayLinkSetOutputCallback(displayLink, { (_, _, _, _, _, userInfo) -> CVReturn in
            guard let userInfo else { return kCVReturnError }
            let animator = Unmanaged<DisplayLinkAnimator>.fromOpaque(userInfo).takeUnretainedValue()

            animator.stateLock.lock()
            let currentHandler = animator.handler
            let active = animator.running
            animator.stateLock.unlock()
            guard active, let currentHandler else { return kCVReturnSuccess }

            let keepRunning = currentHandler()
            if !keepRunning {
                DispatchQueue.main.async {
                    animator.stop()
                }
            }
            return kCVReturnSuccess
        }, retainedSelfPointer)

        CVDisplayLinkStart(displayLink)
    }

    func stop() {
        stateLock.lock()
        let wasRunning = running
        running = false
        handler = nil
        stateLock.unlock()

        if let displayLink {
            CVDisplayLinkStop(displayLink)
        }
        displayLink = nil
        if let pointer = retainedSelfPointer {
            retainedSelfPointer = nil
            Unmanaged<DisplayLinkAnimator>.fromOpaque(pointer).release()
        }
    }

    deinit {
        // Safety net: make absolutely sure the CVDisplayLink is stopped even
        // if stop() was never called.
        if let displayLink {
            CVDisplayLinkStop(displayLink)
        }
    }
}
