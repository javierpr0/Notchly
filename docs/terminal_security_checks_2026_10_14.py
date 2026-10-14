#!/usr/bin/env python3
"""Exercise production security adapter against the built SwiftTerm module."""
import argparse
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument('--products', type=Path)
args = parser.parse_args()
if args.products:
    products = args.products
else:
    candidates = list((Path.home() / 'Library/Developer/Xcode/DerivedData').glob('Notchy-*/Build/Products/Debug/SwiftTerm.o'))
    if len(candidates) != 1:
        parser.error('Build Debug first and pass --products with its Build/Products/Debug directory.')
    products = candidates[0].parent

with tempfile.TemporaryDirectory(prefix='notchly-terminal-security-') as temporary:
    root = Path(temporary)
    source = root / 'main.swift'
    source.write_text(r'''
import Foundation
import AppKit
import Darwin
import SwiftTerm

final class CoreSpy: TerminalDelegate {
    var clipboardCalls = 0
    var title = ""
    var directoryCalls = 0
    var responses = Data()
    func send(source: Terminal, data: ArraySlice<UInt8>) { responses.append(contentsOf: data) }
    func setTerminalTitle(source: Terminal, title: String) { self.title = title }
    func hostCurrentDirectoryUpdated(source: Terminal) { directoryCalls += 1 }
    func clipboardCopy(source: Terminal, content: Data) { clipboardCalls += 1 }
}

final class ViewSpy: TerminalViewDelegate {
    var clipboardCalls = 0
    var events: [String] = []
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) { events.append("size:\(newCols):\(newRows)") }
    func setTerminalTitle(source: TerminalView, title: String) { events.append("title:\(title)") }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) { events.append("cwd:\(directory ?? "nil")") }
    func send(source: TerminalView, data: ArraySlice<UInt8>) { events.append("send:\(String(decoding: data, as: UTF8.self))") }
    func scrolled(source: TerminalView, position: Double) { events.append("scroll:\(position)") }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) { events.append("range:\(startY):\(endY)") }
    func bell(source: TerminalView) { events.append("bell") }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) { events.append("iterm:\(String(decoding: content, as: UTF8.self))") }
    func clipboardCopy(source: TerminalView, content: Data) { clipboardCalls += 1 }
}

let core = CoreSpy()
let terminal = Terminal(delegate: core)
let payload = "\u{1b}]52;c;Zml4dHVyZQ==\u{7}"
terminal.feed(text: payload)
precondition(core.clipboardCalls == 1)
TerminalSecurityDelegate.blockOSC52(in: terminal)
for _ in 0..<2000 { terminal.feed(text: payload) }
let fragmented = Array("\u{1b}]52;c;Zml4dHVyZQ==\u{1b}\\".utf8)
for byte in fragmented { terminal.feed(byteArray: [byte]) }
terminal.feed(text: "\u{1b}c")
terminal.feed(text: payload)
terminal.feed(byteArray: [0x9d] + Array("52;c;Zml4dHVyZQ==".utf8) + [0x9c])
let responseCount = core.responses.count
terminal.feed(text: "\u{1b}]52;c;?\u{7}")
precondition(core.clipboardCalls == 1 && core.responses.count == responseCount)
terminal.feed(text: "\u{1b}]2;safe-title\u{7}\u{1b}]7;file:///fixture\u{7}visible text")
precondition(core.title == "safe-title" && core.directoryCalls == 1)
print("OSC52_BUILTIN_BASELINE_CALLBACKS=1")
print("OSC52_PROTECTED_CALLBACKS=0; FRAGMENTATION_RESET_C1_QUERY=pass")
print("OTHER_OSC_CALLBACKS_PRESERVED=true")

let view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
let forwarded = ViewSpy()
view.terminalDelegate = forwarded
view.feed(text: payload)
precondition(forwarded.clipboardCalls == 0)
print("MACOS_1_12_CORE_DOES_NOT_FORWARD_CLIPBOARD_TO_VIEW_DELEGATE=true")
var gesture = false
var opened: [String] = []
let secured = TerminalSecurityDelegate(forwarding: forwarded, canOpenLink: { _ in gesture }, openURL: { opened.append($0.absoluteString) })
view.terminalDelegate = secured
TerminalSecurityDelegate.blockOSC52(in: view.getTerminal())
view.feed(text: payload)
view.terminalDelegate?.clipboardCopy(source: view, content: Data("untrusted".utf8))
precondition(forwarded.clipboardCalls == 0)
view.terminalDelegate?.requestOpenLink(source: view, link: "https://example.com", params: [:])
precondition(opened.isEmpty)
gesture = true
for link in ["javascript:alert(1)", "file:///tmp/fixture", "vscode://file/tmp/fixture", "ssh://host", "https://trusted@evil.example"] {
    view.terminalDelegate?.requestOpenLink(source: view, link: link, params: ["id": "spoof"])
}
precondition(opened.isEmpty)
for link in ["http://localhost:3000", "https://example.com", "mailto:dev@example.com"] {
    view.terminalDelegate?.requestOpenLink(source: view, link: link, params: [:])
}
precondition(opened.count == 3)
view.terminalDelegate?.send(source: view, data: Array("literal input".utf8)[...])
view.terminalDelegate?.sizeChanged(source: view, newCols: 100, newRows: 40)
view.terminalDelegate?.setTerminalTitle(source: view, title: "title")
view.terminalDelegate?.hostCurrentDirectoryUpdate(source: view, directory: "file:///fixture")
view.terminalDelegate?.scrolled(source: view, position: 0.5)
view.terminalDelegate?.rangeChanged(source: view, startY: 1, endY: 4)
view.terminalDelegate?.bell(source: view)
view.terminalDelegate?.iTermContent(source: view, content: Array("unknown".utf8)[...])
precondition(forwarded.events == ["send:literal input", "size:100:40", "title:title", "cwd:file:///fixture", "scroll:0.5", "range:1:4", "bell", "iterm:unknown"])
print("ADAPTER_CLIPBOARD_DENIED=true; URL_GESTURE_ALLOWLIST=pass")
print("FORWARDED_NATIVE_CALLBACKS=8/8")
print("SYSTEM_CLIPBOARD_AND_EXTERNAL_APPS_UNTOUCHED=true")
final class RecordingLocalView: LocalProcessTerminalView {
    var output = Data()
    override func dataReceived(slice: ArraySlice<UInt8>) {
        output.append(contentsOf: slice)
        super.dataReceived(slice: slice)
    }
}

func verifyNativeTransport() throws {
    let local = RecordingLocalView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
    let protected = TerminalSecurityDelegate(forwarding: local, canOpenLink: { _ in false }, openURL: { _ in preconditionFailure("unexpected app open") })
    local.terminalDelegate = protected
    TerminalSecurityDelegate.blockOSC52(in: local.getTerminal())
    local.startProcess(executable: "/bin/cat", args: [], environment: ["TERM=xterm-256color", "LANG=C"],
                       currentDirectory: FileManager.default.temporaryDirectory.path)
    defer { withExtendedLifetime(protected) {}; local.terminate() }
    local.send(txt: "NOTCHLY_NATIVE_PROXY_LITERAL\n")
    let deadline = Date().addingTimeInterval(3)
    while !String(decoding: local.output, as: UTF8.self).contains("NOTCHLY_NATIVE_PROXY_LITERAL"), Date() < deadline {
        _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    guard String(decoding: local.output, as: UTF8.self).contains("NOTCHLY_NATIVE_PROXY_LITERAL") else {
        throw NSError(domain: "NativeTransport", code: 1)
    }
    local.getTerminal().resize(cols: 100, rows: 40)
    local.terminalDelegate?.sizeChanged(source: local, newCols: 100, newRows: 40)
    var size = winsize()
    guard ioctl(local.process.childfd, TIOCGWINSZ, &size) == 0, size.ws_col == 100, size.ws_row == 40 else {
        throw NSError(domain: "NativeTransport", code: 2)
    }
    print("LIVE_NATIVE_PTY_SEND_AND_RESIZE=pass")
}
try verifyNativeTransport()
''')
    executable = root / 'probe'
    subprocess.run(['xcrun', 'swiftc', '-I', str(products),
                    str(ROOT / 'Notchy/TerminalLinkPolicy.swift'), str(ROOT / 'Notchy/TerminalSecurityDelegate.swift'),
                    str(source), str(products / 'SwiftTerm.o'), '-o', str(executable)], check=True, timeout=60)
    subprocess.run([str(executable)], check=True, timeout=20)
