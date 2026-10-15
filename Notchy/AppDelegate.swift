import AppKit
import Sparkle
import SwiftUI
import UserNotifications

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private let statusItem: NSStatusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private lazy var panel: TerminalPanel = TerminalPanel(sessionStore: sessionStore)
    private var notchWindow: NotchWindow?
    private let sessionStore = SessionStore.shared
    private var updaterController: SPUStandardUpdaterController?
    private var hoverHideTimer: Timer?
    private var hoverGlobalMonitor: Any?
    private var hoverLocalMonitor: Any?
    private var hotkeyMonitor: Any?
    /// Whether the panel was opened via notch hover (vs status item click)
    private var panelOpenedViaHover = false
    private let hoverMargin: CGFloat = 15
    private let hoverHideDelay: TimeInterval = 0.06

    private var replaceNotch: Bool {
        get {
            if UserDefaults.standard.object(forKey: "replaceNotch") == nil { return true }
            return UserDefaults.standard.bool(forKey: "replaceNotch")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "replaceNotch")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopHoverTracking()
        sessionStore.saveSessions(terminating: true)
        UserDefaults.standard.synchronize()
        if let monitor = hotkeyMonitor {
            NSEvent.removeMonitor(monitor)
            hotkeyMonitor = nil
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            await PrivacyPreferences.shared.initializeIfNeeded()
            finishLaunching()
        }
    }

    private func finishLaunching() {
        syncSparkleLanguage()
        setupStatusItem()
        setupPanel()
        if replaceNotch {
            setupNotchWindow()
        }
        setupHotkey()
        setupNotificationActions()
        setupUpdater()
        observeUpdaterWindows()
        Task { await FullDiskAccessChecker.promptIfNeeded() }

        // Spawn one idle shell in the background so the user's next "+" tab
        // (or the next session selection that needs a fresh terminal) skips
        // the ~100–500ms fork + exec + shell-startup cost.
        TerminalManager.shared.prepareWarmTerminal()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCheckForUpdates),
            name: .NotchyCheckForUpdates,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateStatusItemTitle),
            name: .NotchyNotchStatusChanged,
            object: nil
        )
    }

    /// Sparkle's update / progress / installed-version windows are plain
    /// NSWindows at .normal level, so our floating TerminalPanel obscures
    /// them. Watch every NSWindow that becomes key and, if it's owned by
    /// Sparkle, raise it to a level above the panel and the notch pill.
    private func observeUpdaterWindows() {
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let window = note.object as? NSWindow,
                  Self.isSparkleWindow(window) else { return }
            // .popUpMenu (101) is above .floating (3), .statusBar (25), and
            // .modalPanel (8) — guarantees the update prompt is reachable
            // even with the notch + panel both showing.
            window.level = .popUpMenu
            window.collectionBehavior.insert(.moveToActiveSpace)
            self?.notchWindow?.endHover()
        }
    }

    private static func isSparkleWindow(_ window: NSWindow) -> Bool {
        let className = String(describing: type(of: window))
        if className.hasPrefix("SU") || className.contains("Sparkle") { return true }
        if let delegate = window.delegate {
            let delegateClass = String(describing: type(of: delegate))
            if delegateClass.hasPrefix("SU") || delegateClass.contains("Sparkle") { return true }
        }
        return false
    }

    @objc private func handleCheckForUpdates() {
        updaterController?.checkForUpdates(nil)
    }

    private func syncSparkleLanguage() {
        let lang = L10n.shared.language.rawValue
        UserDefaults.standard.set([lang], forKey: "AppleLanguages")
    }

    private func setupUpdater() {
        do {
            let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
            try controller.updater.start()
            updaterController = controller
            // Check on every launch; if an update exists Sparkle notifies the user
            // and lets them choose when to install/relaunch (no silent auto-install,
            // so running terminals are never yanked from under an active session).
            // Scheduled checks otherwise only fire once the 24h interval lapses.
            controller.updater.checkForUpdatesInBackground()
        } catch {
            NSLog("Sparkle updater failed to start: \(error)")
        }
    }

    private func setupStatusItem() {
        if let button = statusItem.button {
            // Copy before mutating: the named image is cached asset-backed,
            // and the asset catalog carries no accessibility description.
            if let named = NSImage(named: "menuIcon"), let image = named.copy() as? NSImage {
                image.accessibilityDescription = "Notchy"
                button.image = image
            }
            button.image?.isTemplate = true  // lets macOS handle light/dark mode
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageLeading
        }
    }

    /// Shows the number of sessions actively working next to the menu bar icon
    /// (blank when none). Driven by `.NotchyNotchStatusChanged`.
    @objc private func updateStatusItemTitle() {
        guard let button = statusItem.button else { return }
        let count = sessionStore.sessions.filter { $0.terminalStatus == .working }.count
        button.title = count > 0 ? " \(count)" : ""
    }

    private func setupPanel() {
        // When the panel hides for any reason, clean up hover tracking
        NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.panel.isVisible else { return }
            self.notchWindow?.endHover()
            self.panelOpenedViaHover = false
            self.stopHoverTracking()
        }
        // When panel becomes key (user clicked on it), stop hover tracking
        // since resign-key will handle hiding from here
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if self.panelOpenedViaHover {
                self.panelOpenedViaHover = false
                self.stopHoverTracking()
            }
        }
    }

    private func setupNotchWindow() {
        notchWindow = NotchWindow { [weak self] in
            self?.notchHovered()
        }
        notchWindow?.isPanelVisible = { [weak self] in
            self?.panel.isVisible ?? false
        }
    }

    private func setupHotkey() {
        installHotkeyIfEnabled()
        // The settings popover can flip the preference at runtime — re-evaluate.
        hotkeyDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.installHotkeyIfEnabled()
        }
    }

    private var hotkeyDefaultsObserver: Any?

    static let globalHotkeyEnabledKey = "globalBacktickHotkeyEnabled"

    /// The monitor deliberately does NOT consume the keystroke: a consuming
    /// event tap on a bare backtick would make typing a literal ` impossible
    /// in every other app. The trade-off is that, with Input Monitoring
    /// granted, the backtick both reaches the focused app and toggles the
    /// panel — documented in the settings toggle so users can turn it off.
    ///
    /// Without Input Monitoring the monitor silently receives nothing, so
    /// the shortcut does nothing; the settings popover surfaces that state
    /// next to the toggle instead of interrupting with a modal prompt.
    private func installHotkeyIfEnabled() {
        if let monitor = hotkeyMonitor {
            NSEvent.removeMonitor(monitor)
            hotkeyMonitor = nil
        }
        guard UserDefaults.standard.object(forKey: Self.globalHotkeyEnabledKey) as? Bool ?? true else { return }

        // Global monitor: fires when another app is focused (backtick = keyCode 50)
        hotkeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 50,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.function).isEmpty
            else { return }
            DispatchQueue.main.async { self?.togglePanel() }
        }
    }

    private func notchHovered() {
        guard !panel.isVisible else { return }
        showPanelBelowNotch()
        panelOpenedViaHover = true
        startHoverTracking()
    }

    private func showPanelBelowNotch() {
        guard let screen = NSScreen.builtIn else { return }
        panel.showPanelCentered(on: screen)
    }

    // MARK: - Hover-to-hide tracking

    private func startHoverTracking() {
        stopHoverTracking()
        hoverGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            self?.checkHoverBounds()
        }
        hoverLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            self?.checkHoverBounds()
            return event
        }
    }

    private func stopHoverTracking() {
        hoverHideTimer?.invalidate()
        hoverHideTimer = nil
        if let monitor = hoverGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            hoverGlobalMonitor = nil
        }
        if let monitor = hoverLocalMonitor {
            NSEvent.removeMonitor(monitor)
            hoverLocalMonitor = nil
        }
    }

    private func checkHoverBounds() {
        guard panel.isVisible, panelOpenedViaHover, !sessionStore.isPinned, !sessionStore.isShowingDialog else {
            cancelHoverHide()
            return
        }

        let mouse = NSEvent.mouseLocation
        let inNotch = notchWindow?.frame.insetBy(dx: -hoverMargin, dy: -hoverMargin).contains(mouse) ?? false
        let inPanel = panel.frame.insetBy(dx: -hoverMargin, dy: -hoverMargin).contains(mouse)

        if inNotch || inPanel {
            cancelHoverHide()
        } else {
            scheduleHoverHide()
        }
    }

    private func scheduleHoverHide() {
        guard hoverHideTimer == nil else { return }
        hoverHideTimer = Timer.scheduledTimer(withTimeInterval: hoverHideDelay, repeats: false) { [weak self] _ in
            guard let self else { return }
            // The one-shot timer has fired and is now invalid; clear the
            // reference unconditionally so a future scheduleHoverHide() isn't
            // blocked by the `hoverHideTimer == nil` guard. Without this, a
            // failed re-check (mouse re-entered bounds within the delay) would
            // leave a stale non-nil timer and permanently disable auto-hide.
            self.hoverHideTimer = nil
            // Re-check one more time before hiding (mouse may have returned)
            let mouse = NSEvent.mouseLocation
            let inNotch = self.notchWindow?.frame.insetBy(dx: -self.hoverMargin, dy: -self.hoverMargin).contains(mouse) ?? false
            let inPanel = self.panel.frame.insetBy(dx: -self.hoverMargin, dy: -self.hoverMargin).contains(mouse)
            if !inNotch && !inPanel && !self.sessionStore.isPinned && !self.sessionStore.isShowingDialog {
                self.panel.hidePanel()
                self.notchWindow?.endHover()
                self.panelOpenedViaHover = false
                self.stopHoverTracking()
            }
        }
    }

    private func cancelHoverHide() {
        hoverHideTimer?.invalidate()
        hoverHideTimer = nil
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        showContextMenu()
    }

    private func togglePanel() {
        if panel.isVisible {
            panel.hidePanel()
            notchWindow?.endHover()
            panelOpenedViaHover = false
            stopHoverTracking()
        } else {
            panelOpenedViaHover = false
            showPanelBelowStatusItem()
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let notchItem = NSMenuItem(
            title: L10n.shared.showInNotch,
            action: #selector(toggleReplaceNotch),
            keyEquivalent: ""
        )
        notchItem.target = self
        notchItem.state = replaceNotch ? .on : .off
        menu.addItem(notchItem)

        menu.addItem(.separator())

        if !sessionStore.sessions.isEmpty {
            for session in sessionStore.sessions {
                let item = NSMenuItem(
                    title: session.projectName,
                    action: #selector(selectSession(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = session.id
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        let newItem = NSMenuItem(
            title: L10n.shared.newSession,
            action: #selector(createNewSession),
            keyEquivalent: "n"
        )
        newItem.target = self
        menu.addItem(newItem)
        menu.addItem(.separator())

        // Checkpoint section
        let eligibleSessions = sessionStore.checkpointEligibleSessions
        var saveItems: [UUID: NSMenuItem] = [:]
        var restoreItems: [UUID: NSMenuItem] = [:]
        if !eligibleSessions.isEmpty {
            menu.addItem(.separator())

            let headingItem = NSMenuItem(title: L10n.shared.checkpoint, action: nil, keyEquivalent: "")
            headingItem.isEnabled = false
            menu.addItem(headingItem)

            let saveItem = NSMenuItem(
                title: L10n.shared.save,
                action: nil,
                keyEquivalent: ""
            )
            let saveMenu = NSMenu()
            saveMenu.autoenablesItems = false
            for session in eligibleSessions {
                let item = NSMenuItem(
                    title: session.projectName,
                    action: #selector(createCheckpoint(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = session.id
                item.isEnabled = false
                saveItems[session.id] = item
                saveMenu.addItem(item)
            }
            saveItem.submenu = saveMenu
            menu.addItem(saveItem)

            let restoreItem = NSMenuItem(
                title: L10n.shared.restoreFrom,
                action: nil,
                keyEquivalent: ""
            )
            let restoreMenu = NSMenu()
            restoreMenu.autoenablesItems = false
            for session in eligibleSessions {
                guard session.checkpointDirectory != nil else { continue }
                let item = NSMenuItem(
                    title: session.projectName,
                    action: #selector(restoreLastCheckpoint(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = session.id
                item.isEnabled = false
                restoreItems[session.id] = item
                restoreMenu.addItem(item)
            }
            if restoreMenu.items.count > 0 {
                restoreItem.submenu = restoreMenu
                menu.addItem(restoreItem)
            }
        }

        menu.addItem(.separator())

        let updateItem = NSMenuItem(
            title: L10n.shared.checkForUpdates,
            action: #selector(checkForUpdates),
            keyEquivalent: ""
        )
        updateItem.target = self
        updateItem.isEnabled = updaterController?.updater.canCheckForUpdates ?? false
        menu.addItem(updateItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: L10n.shared.quitNotchly,
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        menu.addItem(quitItem)

        let projects = eligibleSessions.compactMap { session in
            session.checkpointDirectory.map { CheckpointProject(id: session.id, name: session.projectName, directory: $0) }
        }
        Task { [weak self, weak menu] in
            let snapshot = await Task.detached(priority: .utility) {
                CheckpointManager.shared.availability(for: projects)
            }.value
            guard let self, let menu else { return }
            for project in projects {
                guard let session = self.sessionStore.sessions.first(where: { $0.id == project.id }),
                      session.projectName == project.name, session.checkpointDirectory == project.directory else { continue }
                saveItems[project.id]?.isEnabled = snapshot[project.id]?.isRepository == true
                restoreItems[project.id]?.isEnabled = snapshot[project.id]?.latest != nil
            }
            menu.update()
        }

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func selectSession(_ sender: NSMenuItem) {
        guard let sessionId = sender.representedObject as? UUID else { return }
        sessionStore.selectSession(sessionId)
        showPanelBelowStatusItem()
    }

    @objc private func createCheckpoint(_ sender: NSMenuItem) {
        guard let sessionId = sender.representedObject as? UUID else { return }
        sessionStore.createCheckpoint(for: sessionId)
    }

    @objc private func restoreLastCheckpoint(_ sender: NSMenuItem) {
        guard let sessionId = sender.representedObject as? UUID,
              let session = sessionStore.sessions.first(where: { $0.id == sessionId }),
              let dir = session.checkpointDirectory else { return }
        let projectName = session.projectName
        Task { [weak self] in
            let latest = await Task.detached(priority: .userInitiated) {
                CheckpointManager.shared.checkpoints(for: projectName, in: dir).first
            }.value
            guard let self, let latest,
                  let current = self.sessionStore.sessions.first(where: { $0.id == sessionId }),
                  current.checkpointDirectory == dir, current.projectName == projectName else { return }
            self.sessionStore.restoreCheckpoint(latest, for: sessionId)
        }
    }

    @objc private func toggleReplaceNotch() {
        replaceNotch = !replaceNotch
        if replaceNotch {
            setupNotchWindow()
        } else {
            notchWindow?.orderOut(nil)
            notchWindow = nil
        }
    }

    @objc private func checkForUpdates() {
        updaterController?.checkForUpdates(nil)
    }

    @objc private func createNewSession() {
        sessionStore.createQuickSession()
        showPanelBelowStatusItem()
    }

    private func showPanelBelowStatusItem() {
        if let button = statusItem.button,
           let window = button.window {
            let buttonRect = button.convert(button.bounds, to: nil)
            let screenRect = window.convertToScreen(buttonRect)
            // The status item's own screen, not whichever display happens to
            // hold the key window right now.
            panel.showPanel(below: screenRect, on: window.screen)
        }
    }

    // MARK: - Notification actions

    private func setupNotificationActions() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let view = UNNotificationAction(
            identifier: "VIEW",
            title: L10n.shared.viewAction,
            options: [.foreground]
        )
        let category = UNNotificationCategory(
            identifier: AppNotification.sessionCategory,
            actions: [view],
            intentIdentifiers: [],
            options: []
        )
        // "Needs input" notifications also offer Continue, which approves the
        // prompt in place (no .foreground → app stays in background).
        let continueAction = UNNotificationAction(
            identifier: "CONTINUE",
            title: L10n.shared.continueAction,
            options: []
        )
        let waitingCategory = UNNotificationCategory(
            identifier: AppNotification.sessionWaitingCategory,
            actions: [continueAction, view],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category, waitingCategory])
    }

    /// Tapping the notification (or its "View" action) brings Notchly forward
    /// and opens the session that fired it.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let userInfo = response.notification.request.content.userInfo
        guard let idString = userInfo[AppNotification.sessionIdKey] as? String,
              let id = UUID(uuidString: idString) else {
            completionHandler()
            return
        }
        // Acting on one notification clears every delivered notification for the
        // same session — otherwise repeated waiting/completed events stack up as
        // stale duplicates that are never cleaned (each used a fresh UUID id).
        center.getDeliveredNotifications { notifications in
            let staleIds = notifications
                .filter { ($0.request.content.userInfo[AppNotification.sessionIdKey] as? String) == idString }
                .map { $0.request.identifier }
            if !staleIds.isEmpty {
                center.removeDeliveredNotifications(withIdentifiers: staleIds)
            }
        }
        if response.actionIdentifier == "CONTINUE" {
            DispatchQueue.main.async { [weak self] in
                self?.sessionStore.approveWaitingPane(id)
            }
            completionHandler()
            return
        }
        DispatchQueue.main.async { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            self?.sessionStore.selectSession(id)
            self?.showPanelBelowStatusItem()
        }
        completionHandler()
    }

}
