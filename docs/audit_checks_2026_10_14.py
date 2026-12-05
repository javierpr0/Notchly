#!/usr/bin/env python3
import json
from pathlib import Path
import subprocess
import tempfile
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[1]


def run_swift(folder, sources, program):
    main = folder / "main.swift"
    main.write_text(program)
    executable = folder / "probe"
    compilation = subprocess.run(
        ["swiftc", *map(str, sources), str(main), "-o", str(executable)],
        capture_output=True, text=True, timeout=60,
    )
    if compilation.returncode:
        raise RuntimeError(compilation.stderr)
    return subprocess.check_output([str(executable)], text=True, timeout=15)


with tempfile.TemporaryDirectory(prefix="notchly-audit-") as temporary:
    work = Path(temporary)
    core = work / "core"
    core.mkdir()
    sources = [ROOT / "Notchy" / name for name in (
        "SplitNode.swift", "TerminalSession.swift", "SessionPersistence.swift",
        "ShellSafety.swift", "BoundedFileIO.swift", "AgentQueuePolicy.swift", "AgentLaunchPolicy.swift", "WorktreeManager.swift", "CheckpointManager.swift", "ProcessRunner.swift",
    )]
    print(run_swift(core, sources, r'''
import Foundation
import Darwin
let fm = FileManager.default
let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let store = root.appendingPathComponent("store/sessions.json")
umask(0o022)
var session = TerminalSession(projectName: "fixture")
let pane = session.focusedPaneId
let endpoint = AgentQueueEndpoint(paneId: pane, instanceId: UUID(), phase: .ready,
    snapshot: AgentPromptSnapshot(processVerified: true, processRunning: true, bracketedPaste: true,
                                  emptyPrompt: true, working: false, waiting: false, body: "fixture"))
func persistAndDeliver(_ session: inout TerminalSession, to endpoint: AgentQueueEndpoint, file: URL) throws -> QueuedAgentTask? {
    guard let intent = session.prepareQueuedDelivery(to: endpoint) else { return nil }
    try SessionPersistence.save([PersistedSession(from: session)], activeSessionId: session.id, to: file)
    guard session.finishQueuedDelivery(intent, persisted: true, to: endpoint, send: { _ in true }) else { return nil }
    return session.taskQueue.tasks.first { $0.id == intent.task.id }
}
session.taskQueue.enqueue("printf AUDIT_PROMPT_REACHED_SHELL", forPane: pane)
let firstDelivery = try persistAndDeliver(&session, to: endpoint, file: store)!
let dirAttrs = try fm.attributesOfItem(atPath: store.deletingLastPathComponent().path)
let attrs = try fm.attributesOfItem(atPath: store.path)
print("SESSION_DIRECTORY_MODE=\(String((dirAttrs[.posixPermissions] as! NSNumber).intValue, radix: 8))")
print("SESSION_FILE_MODE=\(String((attrs[.posixPermissions] as! NSNumber).intValue, radix: 8))")
let loaded = try SessionPersistence.load(from: store)!
var restored = TerminalSession(persisted: loaded.sessions[0])
restored.taskQueue.enqueue("second fixture", forPane: pane)
print("QUEUE_RUNNING_CANCELLED_AFTER_RESTORE=\(restored.taskQueue.tasks.first?.state == .cancelled)")
let nextDelivery = try persistAndDeliver(&restored, to: endpoint, file: store)
print("QUEUE_PENDING_CAN_SUBMIT=\(nextDelivery != nil)")
print("QUEUE_CRASH_DOES_NOT_REPLAY=\(nextDelivery?.id != firstDelivery.id)")
print("QUEUE_UNCERTAIN_PROMPT_RETRYABLE=\(restored.taskQueue.retryPrompt(for: firstDelivery.id) == firstDelivery.prompt)")
let future = root.appendingPathComponent("future.json")
var envelope = PersistedSessionsFile(sessions: [PersistedSession(from: session)], activeSessionId: session.id)
envelope.version = 999
try JSONEncoder().encode(envelope).write(to: future)
let futureBytes = try Data(contentsOf: future)
do {
    _ = try SessionPersistence.load(from: future)
    print("FUTURE_VERSION_REJECTED=false")
} catch { print("FUTURE_VERSION_REJECTED=true") }
do {
    try SessionPersistence.save([], activeSessionId: nil, to: future)
    print("FUTURE_VERSION_OVERWRITE_BLOCKED=false")
} catch { print("FUTURE_VERSION_OVERWRITE_BLOCKED=true") }
print("FUTURE_BYTES_PRESERVED=\(try Data(contentsOf: future) == futureBytes)")
let unsafe = "a\u{001b}[201~\nb"
var unsafeSession = TerminalSession(projectName: "unsafe fixture")
unsafeSession.splitRoot = .pane(id: pane, workingDirectory: root.path)
unsafeSession.taskQueue.enqueue(unsafe, forPane: pane)
let prompt = try persistAndDeliver(&unsafeSession, to: endpoint, file: root.appendingPathComponent("unsafe.json"))!.prompt
print("QUEUED_PROMPT_RETAINS_ESC=\(prompt.contains("\u{001b}")); RETAINS_NEWLINE=\(prompt.contains("\n"))")
let project = TerminalSession(projectName: "fixture", projectPath: "/tmp/fixture/project")
print("CHECKPOINT_DIRECTORY=\(project.checkpointDirectory!)")
''').strip())

    stores = work / "stores"
    stores.mkdir()
    fixture_home = stores / "home"
    fixture_home.mkdir()
    (fixture_home / ".zsh_history").write_text(
        "\n".join(f"printf audit_fixture_{i}" for i in range(500))
    )
    store_sources = []
    for name in ("CommandStore.swift", "SessionHistoryManager.swift"):
        source = (ROOT / "Notchy" / name).read_text()
        source = source.replace(
            "FileManager.default.homeDirectoryForCurrentUser",
            "URL(fileURLWithPath: " + json.dumps(str(fixture_home)) + ")",
        )
        destination = stores / name
        destination.write_text(source)
        store_sources.append(destination)
    store_sources.extend(ROOT / "Notchy" / name for name in (
        "StoredCommand.swift", "StaleFilePruner.swift", "ShellSafety.swift", "BoundedFileIO.swift", "CommandRetention.swift",
        "FileAccessIssue.swift", "PrivacyPreferences.swift", "PrivacyDataDeletion.swift", "AutocompleteEngine.swift", "AutocompleteRanker.swift",
    ))
    print(run_swift(stores, store_sources, r'''
import Foundation
let privacy = PrivacyPreferences(initial: .init(terminalOutput: true, commands: true, zshImport: true))
let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let commands = CommandStore(baseDir: root.appendingPathComponent("commands"), historyURL: root.appendingPathComponent("home/.zsh_history"), privacy: privacy)
commands.importHistoryIfNeeded(for: "/fixture")
let count = await commands.commands(for: "/fixture").count
print("SEEDED_COMMANDS=\(count); DECLARED_CAP=500")
let manager = SessionHistoryManager(baseDir: root.appendingPathComponent("history"), privacy: privacy)
let id = UUID()
let bytes = 6 * 1024 * 1024
manager.appendData(Data(repeating: 65, count: bytes), for: id)
manager.flushSync()
let log = manager.logPath(for: id)
let size = ((try? FileManager.default.attributesOfItem(atPath: log.path)[.size]) as? NSNumber)?.intValue ?? 0
print("NO_NEWLINE_LOG_BYTES=\(size); DECLARED_CAP=5242880")
let privateDefaults = PrivacyPreferences()
precondition(privateDefaults.snapshot.values == .init())
let externalHistory = root.appendingPathComponent("home/.zsh_history")
let externalBytes = try Data(contentsOf: externalHistory)
let autocomplete = AutocompleteEngine(store: commands, privacy: privacy)
_ = await autocomplete.suggestions(for: "printf", in: "/fixture")
try await PrivacyDataDeletion.eraseHistoryAndCommands(privacy: privacy, history: manager, commands: commands, autocomplete: autocomplete)
commands.recordCommand("must not return", in: "/fixture")
commands.importHistoryIfNeeded(for: "/fixture")
manager.appendData(Data("must not return".utf8), for: id)
commands.flushSync()
manager.flushSync()
let files = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("commands").path)
let remainingCache = await autocomplete.cachedCommandCount
precondition(files.isEmpty && !FileManager.default.fileExists(atPath: log.path) && remainingCache == 0)
let preservedBytes = try Data(contentsOf: externalHistory)
precondition(preservedBytes == externalBytes)
print("PRIVACY_ERASE_STAYS_DISABLED=true; CACHE_EMPTY=true; ZSH_SOURCE_PRESERVED=true")
''').strip())

    runner = work / "runner"
    runner.mkdir()
    print(run_swift(runner, [ROOT / "Notchy/ProcessRunner.swift"], r'''
import Foundation
for stream in ["stdout", "stderr"] {
    let result = try ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/python3"),
        arguments: ["-c", "import sys; getattr(sys, sys.argv[1]).buffer.write(b'x' * 2097152)", stream],
        directory: URL(fileURLWithPath: "/tmp"), timeout: 3)
    let count = stream == "stdout" ? result.output.utf8.count : result.errorOutput.utf8.count
    print("DRAINED_\(stream.uppercased())_BYTES=\(count)")
}
''').strip())

    payload = "printf AUDIT_PROMPT_REACHED_SHELL\r"
    result = subprocess.run(["/bin/sh"], input=payload, text=True, capture_output=True, timeout=3, cwd=work)
    print("BASELINE_RAW_PROMPT_AT_SHELL=" + result.stdout)

    release = work / "release/scripts"
    release.mkdir(parents=True)
    appcast = release.parent / "appcast.xml"
    appcast.write_text('''<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
<item><sparkle:version>3.0.0</sparkle:version></item>
<item><sparkle:version>2.0.0</sparkle:version></item>
<item><sparkle:version>1.0.0</sparkle:version></item>
</channel></rss>''')
    update = release / "update-appcast.py"
    update.write_text((ROOT / "scripts/update-appcast.py").read_text())
    subprocess.run([
        "python3", str(update), "--version", "2.0.0", "--pub-date", "fixture",
        "--url", "https://example.invalid/fixture.dmg", "--length", "1",
        "--signature-line", 'sparkle:edSignature="fixture" length="1"',
        "--release-notes-url", "https://example.invalid/fixture",
    ], check=True, capture_output=True, timeout=3)
    versions = [element.text for element in ET.parse(appcast).iter("{http://www.andymatuschak.org/xml-namespaces/sparkle}version")]
    print("APPCAST_VERSIONS_AFTER_UPDATING_2=" + json.dumps(versions))

    previews = work / "previews"
    previews.mkdir()
    print(run_swift(previews, [ROOT / "Notchy" / name for name in (
        "ShellSafety.swift", "BoundedFileIO.swift", "PreviewFileLoader.swift", "FileAccessIssue.swift", "TerminalLinkPolicy.swift",
    )], r'''
import Foundation
import Darwin
let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let fifo = root.appendingPathComponent("fifo")
precondition(mkfifo(fifo.path, 0o600) == 0)
let file = root.appendingPathComponent("regular")
try Data("fixture €\n".utf8).write(to: file)
let link = root.appendingPathComponent("link")
try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
let unsafe = [fifo, link, root, URL(fileURLWithPath: "/dev/zero")]
let rejected = try unsafe.filter { if case .unavailable = try PreviewFileLoader.load($0) { return true }; return false }
print("PREVIEW_SPECIAL_FILES_REJECTED=\(rejected.count)/\(unsafe.count)")
if case .text(let text) = try PreviewFileLoader.load(file) { print("PREVIEW_UTF8_PRESERVED=\(text == "fixture €\n")") }
try Data(repeating: 65, count: PreviewFileLoader.maxBytes + 1).write(to: file)
if case .external = try PreviewFileLoader.load(file) { print("PREVIEW_OVERSIZE_REGULAR_FALLBACK=true") }
var gate = PreviewLoadGate()
let previous = gate.begin()
let current = gate.begin()
print("PREVIEW_STALE_DISCARDED=\(!gate.accepts(previous, cancelled: false))")
gate.invalidate()
print("PREVIEW_CLOSED_DISCARDED=\(!gate.accepts(current, cancelled: false))")
let task = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    return await PreviewFileLoader.loadAsync(fifo)
}
if case .failure(let error) = await task.value { print("PREVIEW_CANCELLED_DISCARDED=\(error is CancellationError)") }
let packet = TerminalPastePolicy.packet(for: " a\n\tb\u{1b}[201~\r", bracketed: true)
print("PASTE_SANITIZED_FRAMED_WITHOUT_SUBMIT=\(packet == "\u{1b}[200~ a\n\tb[201~\u{1b}[201~")")
print("PREVIEW_LARGE_IMAGE_REJECTED=\(!PreviewFileLoader.canDecodeImage(width: 4001, height: 4000))")
''').strip())
