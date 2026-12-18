import AppKit

class HistoryViewerPanel: NSPanel {
    private var privacyObserver: NSObjectProtocol?
    private let scrollView: NSScrollView
    private let textView: NSTextView
    private let paneIds: [UUID]
    private var accessIssue: FileAccessIssue?
    private var loadID = UUID()
    private var historyEpoch = PrivacyPreferences.shared.snapshot.historyEpoch
    private let helpButton = NSButton()
    private let retryButton = NSButton()

    init(sessionName: String, paneIds: [UUID]) {
        self.paneIds = paneIds
        scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autoresizingMask = [.width, .height]

        textView = NSTextView(frame: scrollView.contentView.bounds)
        textView.isEditable = false
        textView.isSelectable = true
        textView.autoresizingMask = [.width]
        textView.backgroundColor = NSColor(white: 0.1, alpha: 1)
        textView.textColor = NSColor(white: 0.9, alpha: 1)
        textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true

        scrollView.documentView = textView

        let windowRect = NSRect(x: 0, y: 0, width: 700, height: 500)
        super.init(
            contentRect: windowRect,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )

        self.title = L10n.shared.historyTitle(sessionName)
        self.minSize = NSSize(width: 400, height: 300)
        helpButton.title = L10n.shared.fileAccessHelp
        helpButton.target = self
        helpButton.action = #selector(showAccessHelp)
        helpButton.isHidden = true
        retryButton.title = L10n.shared.fileAccessRetry
        retryButton.target = self
        retryButton.action = #selector(reload)
        retryButton.isHidden = true
        let actions = NSStackView(views: [helpButton, retryButton])
        actions.orientation = .horizontal
        let container = NSStackView(views: [scrollView, actions])
        container.orientation = .vertical
        container.alignment = .leading
        container.translatesAutoresizingMaskIntoConstraints = false
        self.contentView = container
        NSLayoutConstraint.activate([
            scrollView.widthAnchor.constraint(equalTo: container.widthAnchor),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 250),
        ])
        self.isReleasedWhenClosed = false
        self.center()

        privacyObserver = NotificationCenter.default.addObserver(forName: .notchlyPrivacyChanged, object: PrivacyPreferences.shared, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let epoch = PrivacyPreferences.shared.snapshot.historyEpoch
                guard epoch != self.historyEpoch else { return }
                self.historyEpoch = epoch
                self.loadID = UUID()
                self.textView.string = L10n.shared.noHistory
                self.accessIssue = nil
                self.helpButton.isHidden = true
                self.retryButton.isHidden = true
            }
        }
        reload()
    }

    @objc private func showAccessHelp() {
        guard let accessIssue else { return }
        FileAccessHelp.showHelp(for: accessIssue)
    }

    @objc private func reload() {
        let request = UUID()
        loadID = request
        accessIssue = nil
        helpButton.isHidden = true
        retryButton.isHidden = true
        let epoch = PrivacyPreferences.shared.snapshot.historyEpoch
        historyEpoch = epoch
        SessionHistoryManager.shared.readHistoryAsync(for: paneIds) { [weak self] result in
            guard let self, self.loadID == request, PrivacyPreferences.shared.snapshot.historyEpoch == epoch else { return }
            switch result {
            case .success(let content):
                self.textView.string = content.isEmpty ? L10n.shared.noHistory : content
                if !content.isEmpty { self.textView.scrollToEndOfDocument(nil) }
            case .failure(let error):
                guard !(error is CancellationError) else { return }
                let path = (error as NSError).userInfo[NSFilePathErrorKey] as? String
                let url = path.map { URL(fileURLWithPath: $0) } ?? SessionPersistence.fileURL.deletingLastPathComponent().appendingPathComponent("history")
                self.accessIssue = FileAccessIssue.from(error, operation: .history, url: url)
                self.textView.string = self.accessIssue.map { L10n.shared.fileAccessMessage($0) } ?? L10n.shared.noHistory
                self.helpButton.isHidden = self.accessIssue == nil
                self.retryButton.isHidden = false
            }
        }
    }

    /// An accessory app has no File menu, so nothing else maps Esc or Cmd+W to
    /// closing. Esc only closes while the text itself has focus, so it still
    /// dismisses the find bar first when that is what the user is in.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isEscape = event.keyCode == 53 && modifiers.isEmpty && firstResponder === textView
        let isCommandW = event.keyCode == 13 && modifiers == .command
        if isEscape || isCommandW {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func close() {
        loadID = UUID()
        super.close()
    }

    deinit {
        if let token = privacyObserver { NotificationCenter.default.removeObserver(token) }
    }
}
