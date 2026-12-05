import SwiftUI
import SwiftTerm

private class ClickThroughContainerView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // SwiftTerm derives every line's baseline from frame.height; SwiftUI
    // hands us fractional heights, which puts all glyph baselines off the
    // physical pixel grid and renders text slightly blurry. Size the
    // terminal manually, snapped to whole physical pixels.
    override func layout() {
        super.layout()
        guard let terminal = subviews.first else { return }
        let scale = backingScale()
        let snapped = NSRect(
            x: 0,
            y: 0,
            width: floor(bounds.width * scale) / scale,
            height: floor(bounds.height * scale) / scale
        )
        if terminal.frame != snapped {
            terminal.frame = snapped
        }
        syncContentsScale()
    }

    /// SwiftTerm sets `wantsLayer = true` but never assigns `contentsScale`
    /// (see MacTerminalView.setup()). AppKit seeds it from the window at
    /// attach time, but a floating panel dragged between displays of
    /// different DPI — internal Retina to an external 1x monitor and back —
    /// can leave the terminal's layer holding the *previous* scale. The
    /// layer then renders at one density and gets resampled to another,
    /// which reads as intermittently blurry text.
    ///
    /// AppKit calls `viewDidChangeBackingProperties` on exactly that
    /// transition, so re-stamp the scale here and force a full repaint:
    /// SwiftTerm caches glyph runs and would otherwise redraw only dirty
    /// rows at the stale density.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncContentsScale()
        needsLayout = true
        for view in subviews {
            view.setNeedsDisplay(view.bounds)
        }
    }

    private func backingScale() -> CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    /// Propagates the current backing scale to this view's layer and to the
    /// terminal subview's layer. Assigning an unchanged value still marks the
    /// layer dirty, so guard on a real change to avoid needless repaints.
    private func syncContentsScale() {
        let scale = backingScale()
        if let layer, layer.contentsScale != scale {
            layer.contentsScale = scale
        }
        for view in subviews {
            guard let layer = view.layer, layer.contentsScale != scale else { continue }
            layer.contentsScale = scale
            layer.setNeedsDisplay()
        }
    }
}

struct TerminalSessionView: NSViewRepresentable {
    let sessionId: UUID
    let workingDirectory: String
    var launchClaude: Bool = true
    var generation: Int = 0
    var customCommand: String? = nil
    var conversation: ExternalConversationReference? = nil
    var ignoreProjectConfig = false

    class Coordinator {
        var currentSessionId: UUID?
        var currentGeneration: Int = 0
        var attachmentTask: Task<Void, Never>?
        deinit { attachmentTask?.cancel() }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let container = ClickThroughContainerView(frame: .zero)
        container.wantsLayer = true
        attachTerminal(to: container, context: context)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if context.coordinator.currentSessionId != sessionId || context.coordinator.currentGeneration != generation {
            nsView.subviews.forEach { $0.removeFromSuperview() }
            attachTerminal(to: nsView, context: context)
        }
    }

    private func attachTerminal(to container: NSView, context: Context) {
        context.coordinator.currentSessionId = sessionId
        context.coordinator.currentGeneration = generation
        let coordinator = context.coordinator
        coordinator.attachmentTask?.cancel()
        if let terminal = TerminalManager.shared.terminals[sessionId] {
            mount(terminal, in: container)
            return
        }
        coordinator.attachmentTask = Task { [weak coordinator, weak container] in
            let isCurrent = { [weak coordinator] in
                !Task.isCancelled && coordinator?.currentSessionId == sessionId && coordinator?.currentGeneration == generation
                    && SessionStore.shared.sessions.contains {
                        !$0.isSleeping && $0.generation == generation && $0.splitRoot.allPaneIds.contains(sessionId) && !$0.requiresConversationResume(sessionId)
                    }
            }
            let config = conversation == nil && !ignoreProjectConfig ? await ProjectTrustStore.loadTrustedConfig(from: workingDirectory, isCurrent: isCurrent) : nil
            let sanitized = await Task.detached { TerminalManager.sanitizeConfig(config) }.value
            guard isCurrent(), let container else { return }
            let terminal = TerminalManager.shared.terminal(for: sessionId, workingDirectory: workingDirectory,
                launchClaude: launchClaude, customCommand: customCommand, config: sanitized, conversation: conversation)
            mount(terminal, in: container)
        }
    }

    private func mount(_ terminal: LocalProcessTerminalView, in container: NSView) {
        // Remove from previous superview if it was in a different container
        terminal.removeFromSuperview()

        // Manual layout (see ClickThroughContainerView.layout) instead of
        // edge-anchored constraints, so the frame can pixel-snap.
        terminal.translatesAutoresizingMaskIntoConstraints = true
        terminal.autoresizingMask = []
        container.addSubview(terminal)
        container.needsLayout = true
        // A terminal reattached from another container (tab switch, split
        // rebuild) carries its old layer scale; layout() re-stamps it.
        container.layoutSubtreeIfNeeded()

        // Give terminal keyboard focus
        DispatchQueue.main.async {
            terminal.window?.makeFirstResponder(terminal)
            // SwiftTerm builds the MTKView from the view's live geometry, so
            // this has to wait until the terminal is actually in a window and
            // laid out — hence the async hop rather than a call in
            // TerminalManager.terminal(for:).
            if terminal.window != nil {
                TerminalManager.shared.applyGPURenderer(to: terminal)
            }
        }
    }
}
