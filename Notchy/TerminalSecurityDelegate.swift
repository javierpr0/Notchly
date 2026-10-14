import AppKit
import SwiftTerm

final class TerminalSecurityDelegate: TerminalViewDelegate {
    private weak var forwarded: (any TerminalViewDelegate)?
    private let canOpenLink: (TerminalView) -> Bool
    private let openURL: (URL) -> Void

    init(forwarding delegate: any TerminalViewDelegate, canOpenLink: @escaping (TerminalView) -> Bool,
         openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        forwarded = delegate
        self.canOpenLink = canOpenLink
        self.openURL = openURL
    }

    static func blockOSC52(in terminal: Terminal) {
        // Intercept before the built-in base64 decoder or pasteboard delegate.
        terminal.registerOscHandler(code: 52) { _ in }
    }

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard canOpenLink(source), let url = TerminalLinkPolicy.url(from: link) else { return }
        openURL(url)
    }

    func clipboardCopy(source: TerminalView, content: Data) {}

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        forwarded?.sizeChanged(source: source, newCols: newCols, newRows: newRows)
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        forwarded?.setTerminalTitle(source: source, title: title)
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        forwarded?.hostCurrentDirectoryUpdate(source: source, directory: directory)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        forwarded?.send(source: source, data: data)
    }

    func scrolled(source: TerminalView, position: Double) {
        forwarded?.scrolled(source: source, position: position)
    }

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
        forwarded?.rangeChanged(source: source, startY: startY, endY: endY)
    }

    func bell(source: TerminalView) { forwarded?.bell(source: source) }

    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {
        forwarded?.iTermContent(source: source, content: content)
    }
}
