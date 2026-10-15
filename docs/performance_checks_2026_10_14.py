#!/usr/bin/env python3
"""Synthetic storage/cache checks. Uses temporary files and injected Git reads."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument("--baseline", type=Path)
args = parser.parse_args()


def probe(folder, sources, program):
    folder.mkdir()
    main = folder / "main.swift"
    main.write_text(program)
    executable = folder / "probe"
    subprocess.run(["swiftc", "-O", *map(str, sources), str(main), "-o", str(executable)],
                   check=True, capture_output=True, text=True, timeout=60)
    result = subprocess.check_output([str(executable)], text=True, timeout=90)
    return [json.loads(line) for line in result.splitlines() if line.startswith("{")]


rank_program = '''import Foundation
for size in [1000, 10000] {
    let ranker = AutocompleteRanker()
    let start = ProcessInfo.processInfo.systemUptime
    for index in 0..<size {
        _ = ranker.rank(input: "fi", commands: [StoredCommand(text: "fixture \\(index)", count: 1, lastUsed: .distantPast)])
    }
    print("{\\"check\\":\\"ranker\\",\\"operations\\":\\(size),\\"cache_entries\\":\\(ranker.PROBE_COUNT),\\"elapsed_ms\\":\\((ProcessInfo.processInfo.systemUptime - start) * 1000)}")
}
'''

menu_program = '''import Foundation
let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("repo")
try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
for size in [1, 10, 50] {
    var calls = 0
    let manager = CheckpointManager(gitCommand: { arguments, _, _ in
        calls += 1
        Thread.sleep(forTimeInterval: 0.002)
        return arguments.first == "rev-parse" ? ".git" : "refs/Notchy-snapshots/project/2026-10-14_12-00-00 abcdef0"
    })
    let start = ProcessInfo.processInfo.systemUptime
    PROBE_MENU
    print("{\\"check\\":\\"menu\\",\\"sessions\\":\\(size),\\"git_calls\\":\\(calls),\\"elapsed_ms\\":\\((ProcessInfo.processInfo.systemUptime - start) * 1000)}")
}
'''

records_program = '''import Foundation
let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let privacy = PrivacyPreferences(initial: .init(terminalOutput: true, commands: true, zshImport: true))
for size in [1000, 10000] {
    let store = CommandStore(baseDir: root.appendingPathComponent("commands-\\(size)"), historyURL: root.appendingPathComponent("missing-history"), privacy: privacy)
    let start = ProcessInfo.processInfo.systemUptime
    for index in 0..<size { store.recordCommand("fixture \\(index)", in: "/fixture") }
    let commands = await store.commands(for: "/fixture")
    store.flushSync()
    let counts = await store.cacheCounts()
    precondition(commands.count == 500 && counts.directories <= 32 && counts.pending <= 32 && counts.bytes <= 8388608)
    print("{\\"check\\":\\"commands\\",\\"operations\\":\\(size),\\"retained\\":\\(commands.count),\\"cache_bytes\\":\\(counts.bytes),\\"elapsed_ms\\":\\((ProcessInfo.processInfo.systemUptime - start) * 1000)}")
}
for size in [1000, 10000] {
    let manager = SessionHistoryManager(baseDir: root.appendingPathComponent("history-\\(size)"), privacy: privacy)
    let pane = UUID()
    let start = ProcessInfo.processInfo.systemUptime
    let bytes = Data(repeating: 65, count: 1024)
    for _ in 0..<size { manager.appendData(bytes, for: pane) }
    manager.flushSync()
    let stored = (try FileManager.default.attributesOfItem(atPath: manager.logPath(for: pane).path)[.size] as! NSNumber).intValue
    precondition(stored <= 5242880)
    print("{\\"check\\":\\"history\\",\\"operations\\":\\(size),\\"stored_bytes\\":\\(stored),\\"elapsed_ms\\":\\((ProcessInfo.processInfo.systemUptime - start) * 1000)}")
}
'''

with tempfile.TemporaryDirectory(prefix="notchly-performance-") as temporary:
    root = Path(temporary)
    results = {"before": [], "after": []}
    if args.baseline:
        old_ranker = root / "OldRanker.swift"
        old_ranker.write_text((args.baseline / "AutocompleteRanker.swift").read_text().replace(
            "    private var lowercasedCache:", "    var probeCount: Int { lowercasedCache.count }\n    private var lowercasedCache:"))
        results["before"] += probe(root / "before-ranker", [args.baseline / "StoredCommand.swift", old_ranker],
                                   rank_program.replace("PROBE_COUNT", "probeCount"))
        results["before"] += probe(root / "before-menu", [args.baseline / "CheckpointManager.swift", args.baseline / "ProcessRunner.swift"],
                                   menu_program.replace("PROBE_MENU", 'for _ in 0..<size { _ = manager.isGitRepo(in: root.path); _ = manager.checkpoints(for: "project", in: root.path) }'))
    results["after"] += probe(root / "after-ranker", [ROOT / "Notchy" / name for name in
        ["StoredCommand.swift", "AutocompleteRanker.swift", "CommandRetention.swift", "ShellSafety.swift"]],
        rank_program.replace("PROBE_COUNT", "cachedCommandCount"))
    results["after"] += probe(root / "after-menu", [ROOT / "Notchy/CheckpointManager.swift", ROOT / "Notchy/ProcessRunner.swift", ROOT / "Notchy/BoundedFileIO.swift"],
        menu_program.replace("PROBE_MENU", '_ = manager.availability(for: (0..<size).map { _ in CheckpointProject(id: UUID(), name: "project", directory: root.path) })'))
    results["after"] += probe(root / "storage", [ROOT / "Notchy" / name for name in
        ["StoredCommand.swift", "CommandStore.swift", "SessionHistoryManager.swift", "StaleFilePruner.swift", "ShellSafety.swift", "CommandRetention.swift", "BoundedFileIO.swift", "FileAccessIssue.swift", "PrivacyPreferences.swift", "PrivacyDataDeletion.swift", "AutocompleteEngine.swift", "AutocompleteRanker.swift"]], records_program)
    print(json.dumps(results, indent=2))
