import SwiftUI
import AppKit

/// Read-only inline file viewer shown as an overlay inside the panel.
/// Text renders in an NSTextView: the find bar works there, and
/// TerminalPanel's focus-restore whitelist already covers NSTextView, so it
/// keeps keyboard focus inside the non-activating panel. Images render
/// natively; binaries and huge files open in the default external app instead.
struct FilePreviewView: View {
    let request: FilePreviewRequest
    let onDismiss: () -> Void

    private enum Content {
        case text(String)
        case image(NSImage)
        case accessDenied(FileAccessIssue)
    }

    @State private var loadedContent: (requestID: UUID, value: Content)?
    @State private var escMonitor: Any?

    @State private var retryID = UUID()
    @State private var loadGate = PreviewLoadGate()
    @State private var imageScale: CGFloat = 1

    private var content: Content? {
        guard loadedContent?.requestID == request.id else { return nil }
        return loadedContent?.value
    }

    private var canOpenExternally: Bool {
        switch content {
        case .text, .image: return true
        default: return false
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Color.white.opacity(0.1))
            switch content {
            case .text(let string):
                TextFileView(text: string, highlightLine: request.line, highlightColumn: request.column)
            case .image(let image):
                VStack(spacing: 5) {
                    HStack {
                        Button { imageScale = max(0.25, imageScale / 1.25) } label: {
                            Image(systemName: "minus.magnifyingglass").frame(width: 26, height: 24)
                        }
                        .help(L10n.shared.zoomOutImage)
                        .accessibilityLabel(L10n.shared.zoomOutImage)
                        Button { imageScale = 1 } label: {
                            Text("\(Int(imageScale * 100))%").monospacedDigit().frame(minWidth: 44, minHeight: 24)
                        }
                        .help(L10n.shared.reset)
                        Button { imageScale = min(4, imageScale * 1.25) } label: {
                            Image(systemName: "plus.magnifyingglass").frame(width: 26, height: 24)
                        }
                        .help(L10n.shared.zoomInImage)
                        .accessibilityLabel(L10n.shared.zoomInImage)
                    }.buttonStyle(DSPaneControlStyle()).padding(.top, 6)
                    ScrollView([.horizontal, .vertical]) {
                        Image(nsImage: image).resizable()
                            .frame(width: image.size.width * imageScale, height: image.size.height * imageScale)
                            .padding(12)
                    }
                }
            case .accessDenied(let issue):
                VStack(alignment: .leading, spacing: 12) {
                    FileAccessIssueView(issue: issue)
                    Button(L10n.shared.fileAccessRetry) { retryID = UUID() }
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case nil:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: NSColor(white: 0.1, alpha: 1)).opacity(SessionStore.shared.panelOpacity))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(.white.opacity(0.15), lineWidth: 1)
        }
        .task(id: request.id.uuidString + retryID.uuidString) { await load() }
        .onAppear {
            escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.keyCode == 53 else { return event } // Esc
                dismiss()
                return nil
            }
        }
        .onDisappear {
            loadGate.invalidate()
            if let escMonitor { NSEvent.removeMonitor(escMonitor) }
            escMonitor = nil
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 0) {
                    Text(request.url.lastPathComponent)
                        .font(.system(size: 12, weight: .semibold))
                    if let line = request.line {
                        Text(":\(line)" + (request.column.map { ":\($0)" } ?? ""))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(request.url.deletingLastPathComponent().path)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([request.url])
            } label: {
                Image(systemName: "folder").frame(width: 26, height: 24)
            }
            .buttonStyle(DSPaneControlStyle())
            .help(L10n.shared.revealInFinder)
            .accessibilityLabel(L10n.shared.revealInFinder)
            Button {
                NSWorkspace.shared.open(request.url)
            } label: {
                Image(systemName: "arrow.up.forward.app").frame(width: 26, height: 24)
            }
            .buttonStyle(DSPaneControlStyle())
            .help(L10n.shared.openInDefaultApp)
            .accessibilityLabel(L10n.shared.openInDefaultApp)
            .disabled(!canOpenExternally)
            Button(action: dismiss) {
                NotchyIcon(kind: .close).frame(width: 26, height: 24)
            }
            .buttonStyle(DSPaneControlStyle())
            .help(L10n.shared.close)
            .accessibilityLabel(L10n.shared.close)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .foregroundStyle(.white)
    }

    private func dismiss() {
        loadGate.invalidate()
        onDismiss()
    }

    private func load() async {
        guard !Task.isCancelled, SessionStore.shared.filePreview == request else { return }
        loadedContent = nil
        imageScale = 1
        let token = loadGate.begin()
        let epoch = SessionStore.shared.filePreviewEpoch
        let requested = request
        let result = await PreviewFileLoader.loadAsync(requested.url)
        guard loadGate.accepts(token, cancelled: Task.isCancelled),
              SessionStore.shared.filePreviewEpoch == epoch,
              SessionStore.shared.filePreview == requested else { return }

        switch result {
        case .success(.text(let text)):
            loadedContent = (requested.id, .text(text))
        case .success(.image(let image)):
            loadedContent = (requested.id, .image(NSImage(cgImage: image, size: .zero)))
        case .success(.external):
            NSWorkspace.shared.open(requested.url)
            dismiss()
        case .success(.accessDenied(let issue)):
            loadedContent = (requested.id, .accessDenied(issue))
        case .success(.unavailable):
            dismiss()
        case .failure:
            break
        }
    }
}

/// NSTextView-backed read-only text display, mirroring HistoryViewerPanel's
/// configuration (find bar, incremental search, monospaced).
struct TextFileView: NSViewRepresentable {
    let text: String
    let highlightLine: Int?
    let highlightColumn: Int?

    final class Coordinator {
        var scrollGate = PreviewLoadGate()
        var highlightLine: Int?
        var highlightColumn: Int?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.scrollGate.invalidate()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false

        let textView = scrollView.documentView as! NSTextView
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textColor = NSColor(white: 0.9, alpha: 1)
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true

        // Take keyboard focus so ⌘F/arrows work; the panel's focus-restore
        // whitelist (NSTextView) keeps it here until the preview closes.
        DispatchQueue.main.async {
            textView.window?.makeFirstResponder(textView)
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        guard textView.string != text || context.coordinator.highlightLine != highlightLine || context.coordinator.highlightColumn != highlightColumn else { return }
        let coordinator = context.coordinator
        let token = coordinator.scrollGate.begin()
        coordinator.highlightLine = highlightLine
        coordinator.highlightColumn = highlightColumn
        textView.string = text
        guard let line = highlightLine else { return }
        let range = Self.range(ofLine: line, column: highlightColumn, in: text)
        // Defer until after layout so the scroll target exists.
        DispatchQueue.main.async {
            guard coordinator.scrollGate.accepts(token, cancelled: false), textView.window != nil else { return }
            textView.scrollRangeToVisible(range)
            textView.showFindIndicator(for: range)
        }
    }

    /// NSRange of a 1-based line number (the whole line, without its newline).
    private static func range(ofLine line: Int, column: Int?, in text: String) -> NSRange {
        var current = 1
        var start = text.startIndex
        while current < line, let newline = text[start...].firstIndex(of: "\n") {
            start = text.index(after: newline)
            current += 1
        }
        let end = text[start...].firstIndex(of: "\n") ?? text.endIndex
        if let column, column > 0, start < end {
            let position = text.index(start, offsetBy: column - 1, limitedBy: end) ?? end
            if position < end { return NSRange(position..<text.index(after: position), in: text) }
        }
        return NSRange(start..<end, in: text)
    }
}
