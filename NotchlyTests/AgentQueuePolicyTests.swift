import XCTest

func readyAgentEndpoint(paneId: UUID = UUID(), instanceId: UUID = UUID()) -> AgentQueueEndpoint {
    AgentQueueEndpoint(paneId: paneId, instanceId: instanceId, phase: .ready,
                       snapshot: AgentPromptSnapshot(processVerified: true, processRunning: true,
                                                     bracketedPaste: true, emptyPrompt: true,
                                                     working: false, waiting: false, body: "previous response"))
}

@MainActor
final class AgentQueuePolicyTests: XCTestCase {
    func testQueuePresentationHidesUnsupportedEmptySession() {
        let unsupported = AgentQueuePresentation(canEnqueue: false, hasTasks: false,
                                                 persistenceUnavailable: false, deliveryPaused: false,
                                                 hasRecovery: false)
        XCTAssertFalse(unsupported.showsButton)
        XCTAssertFalse(unsupported.showsComposer)
        let compatible = AgentQueuePresentation(canEnqueue: true, hasTasks: false,
                                                persistenceUnavailable: false, deliveryPaused: false,
                                                hasRecovery: false)
        XCTAssertTrue(compatible.showsButton)
        XCTAssertTrue(compatible.showsComposer)
        XCTAssertFalse(compatible.showsNeedsAgent)
    }

    func testQueuePresentationPreservesHistoryAndRecoveryWithoutComposer() {
        let history = AgentQueuePresentation(canEnqueue: false, hasTasks: true,
                                             persistenceUnavailable: false, deliveryPaused: false,
                                             hasRecovery: false)
        XCTAssertTrue(history.showsButton)
        XCTAssertFalse(history.showsComposer)
        XCTAssertTrue(history.showsNeedsAgent)
        let recovery = AgentQueuePresentation(canEnqueue: false, hasTasks: false,
                                              persistenceUnavailable: false, deliveryPaused: false,
                                              hasRecovery: true)
        XCTAssertTrue(recovery.showsButton)
        XCTAssertFalse(recovery.showsComposer)
    }

    func testQueuePresentationBlocksComposerDuringStorageFailureOrPause() {
        for (unavailable, paused) in [(true, false), (false, true), (true, true)] {
            let state = AgentQueuePresentation(canEnqueue: true, hasTasks: false,
                                               persistenceUnavailable: unavailable, deliveryPaused: paused,
                                               hasRecovery: false)
            XCTAssertTrue(state.showsButton)
            XCTAssertFalse(state.showsComposer)
            XCTAssertFalse(state.showsNeedsAgent)
        }
    }

    func testKernelArgumentsParserStopsBeforeEnvironmentAndRejectsTruncation() {
        var count: Int32 = 2
        var bytes = Data(bytes: &count, count: MemoryLayout<Int32>.size)
        bytes.append(Data("/bin/node\0\0node\0script.js\0SECRET=value\0".utf8))
        XCTAssertEqual(AgentProcessProbe.arguments(from: bytes), ["node", "script.js"])
        XCTAssertNil(AgentProcessProbe.arguments(from: bytes.prefix(3)))
        XCTAssertNil(AgentProcessProbe.arguments(from: bytes.prefix(18)))
        XCTAssertEqual(AgentProcessProbe.owner(pid: -1, descriptor: -1, running: true), .unknown)
        XCTAssertEqual(AgentProcessProbe.owner(pid: -1, descriptor: -1, running: false), .stopped)
    }

    func testProcessActivityProtectsRunningAndUnknownProcesses() {
        let process = TerminalProcessIdentity(pid: 123, executable: "/bin/cat")
        XCTAssertEqual(process.label, "cat")
        XCTAssertTrue(TerminalProcessActivity.running([process]).requiresConfirmation)
        XCTAssertTrue(TerminalProcessActivity.unknown.requiresConfirmation)
        XCTAssertFalse(TerminalProcessActivity.idleShell.requiresConfirmation)
        XCTAssertFalse(TerminalProcessActivity.stopped.requiresConfirmation)
        XCTAssertEqual(AgentProcessProbe.activity(pid: -1, descriptor: -1, running: true), .unknown)
        XCTAssertEqual(AgentProcessProbe.activity(pid: -1, descriptor: -1, running: false), .stopped)
    }

    func testClosingMultiplePanesRequiresConsentAndUnchangedProcessIdentity() {
        let first = TerminalStopTarget(paneId: UUID(), instanceId: UUID(), activity: .idleShell)
        let pid = TerminalProcessIdentity(pid: 123, executable: "/bin/cat")
        let second = TerminalStopTarget(paneId: UUID(), instanceId: UUID(), activity: .running([pid]))
        let targets = [first, second]
        XCTAssertTrue(TerminalStopTarget.permitsStop(confirmed: [first], current: [first], userApproved: false))
        XCTAssertFalse(TerminalStopTarget.permitsStop(confirmed: targets, current: targets, userApproved: false))
        XCTAssertTrue(TerminalStopTarget.permitsStop(confirmed: targets, current: targets, userApproved: true))
        let replacement = TerminalStopTarget(paneId: second.paneId, instanceId: UUID(), activity: second.activity)
        XCTAssertFalse(TerminalStopTarget.permitsStop(confirmed: targets, current: [first, replacement], userApproved: true))
        let unknown = TerminalStopTarget(paneId: second.paneId, instanceId: second.instanceId, activity: .unknown)
        XCTAssertFalse(TerminalStopTarget.permitsStop(confirmed: [unknown], current: [unknown], userApproved: true))
        XCTAssertFalse(TerminalStopTarget.permitsStop(confirmed: targets, current: [first], userApproved: true))
    }

    func testTypedLaunchWithPreferencesValidatesArgumentsAndQueueEligibility() {
        XCTAssertEqual(TerminalLaunchRequest.parse("claude --chrome --model sonnet --effort high")?.arguments,
                       ["--chrome", "--model", "sonnet", "--effort", "high"])
        XCTAssertEqual(TerminalLaunchRequest.parse("codex --model example -c model_reasoning_effort=high")?.arguments,
                       ["--model", "example", "-c", "model_reasoning_effort=high"])
        XCTAssertNil(TerminalLaunchRequest.parse("claude --continue --model sonnet"))
        XCTAssertNil(TerminalLaunchRequest.parse("opencode --continue --model provider/model"))
        XCTAssertNil(TerminalLaunchRequest.parse("codex -c sandbox_mode=arbitrary"))
        XCTAssertNil(TerminalLaunchRequest.parse("hermes --model /bad"))
        XCTAssertNil(TerminalLaunchRequest.parse("kiro-cli chat --model example"))
    }

    func testEveryProviderHasTypedLaunchAndOnlyManagedAgentsGetQueue() {
        for provider in AgentProvider.allCases {
            guard let request = TerminalLaunchRequest.parse(provider.launchCommand) else {
                XCTFail("Missing launch for \(provider)"); continue
            }
            XCTAssertEqual(request.provider, provider)
            XCTAssertEqual(request.arguments, provider.defaultArguments)
            if case .managed = request {
                XCTAssertTrue(provider.supportsManagedQueue)
            } else {
                XCTAssertFalse(provider.supportsManagedQueue)
            }
        }
        for command in ["codex; ls", "hermes --unknown", "gemini $(echo x)", "kiro-cli", "grok -x", "bad"] {
            XCTAssertNil(TerminalLaunchRequest.parse(command), command)
        }
    }

    func testAvailabilityUsesOnlyBoundedExecutableNamesAndRegularFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let codex = root.appendingPathComponent("codex")
        try Data("fixture".utf8).write(to: codex)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codex.path)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("gemini"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("grok"), withDestinationURL: URL(fileURLWithPath: "/bin/sh"))
        let environment = AgentLaunchEnvironment(variables: ["PATH": root.path])
        XCTAssertEqual(environment.availableProviders, [.codex])
        XCTAssertEqual(try environment.executable(named: "codex"), ExternalSessionRoots.canonical(codex).path)
        XCTAssertThrowsError(try environment.executable(named: "../codex"))
        XCTAssertThrowsError(try environment.executable(named: "hermes"))
    }

    func testExecutableResolvesKernelPathThroughParentSymlink() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let actual = root.appendingPathComponent("actual")
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: actual)
        let cli = actual.appendingPathComponent("claude")
        try Data("fixture".utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let environment = AgentLaunchEnvironment(variables: ["PATH": alias.path])
        XCTAssertEqual(try environment.executable(named: "claude"), ExternalSessionRoots.canonical(cli).path)
        XCTAssertEqual(AgentProcessProbe.canonicalExecutable("/var"), "/private/var")
    }

    func testManualProviderLaunchResolutionDoesNotEnableQueue() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let shell = root.appendingPathComponent("environment-shell")
        try Data("#!/bin/sh\nexec /bin/sh -c \"$4\"\n".utf8).write(to: shell)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        for provider in AgentProvider.allCases where !provider.supportsManagedQueue {
            let cli = root.appendingPathComponent(provider.executableName)
            try Data("#!/bin/sh\nprintf '%s' \"$*\"\n".utf8).write(to: cli)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
            let request = try XCTUnwrap(TerminalLaunchRequest.parse(provider.launchCommand))
            let launch = try ResolvedTerminalLaunch.resolve(request, shell: shell.path, directory: root.path,
                                                            loginEnvironment: ["PATH": root.path + ":/usr/bin:/bin"])
            XCTAssertNil(launch.managed)
            XCTAssertEqual(launch.executable, ExternalSessionRoots.canonical(cli).path)
            XCTAssertEqual(launch.arguments, provider.defaultArguments)
            let result = try ProcessRunner.run(executable: URL(fileURLWithPath: launch.executable),
                                               arguments: launch.arguments, directory: root)
            XCTAssertEqual(result.status, 0)
            XCTAssertEqual(result.output, provider.defaultArguments.joined(separator: " "))
        }
    }

    func testExplicitConversationResumeUsesValidatedArgvAndPinnedStorage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let shell = root.appendingPathComponent("environment-shell")
        try Data("#!/bin/sh\nexec /bin/sh -c \"$4\"\n".utf8).write(to: shell)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        for (provider, flag, key) in [(AgentProvider.claude, "--resume", "CLAUDE_CONFIG_DIR"),
                                      (.codex, "resume", "CODEX_HOME"), (.openCode, "--session", "XDG_DATA_HOME"),
                                      (.hermes, "--resume", "HERMES_HOME")] {
            let cli = root.appendingPathComponent(provider.executableName)
            try Data("#!/bin/sh\nprintf '%s' \"$*\"\n".utf8).write(to: cli)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
            let reference = ExternalConversationReference(id: .init(provider: provider, sessionID: "session_1"),
                                                          directory: root.path, storageRoot: root.appendingPathComponent("profile space").path)
            let launch = try ResolvedTerminalLaunch.resolve(.conversation(reference), shell: shell.path, directory: root.path,
                extraEnvironment: [key: "/untrusted"], loginEnvironment: ["PATH": root.path + ":/usr/bin:/bin", key: "/other"])
            XCTAssertEqual(launch.arguments, [flag, "session_1"])
            XCTAssertTrue(launch.environment.contains(key + "=" + reference.storageRoot))
            XCTAssertNil(launch.managed)
            let result = try ProcessRunner.run(executable: URL(fileURLWithPath: launch.executable), arguments: launch.arguments, directory: root)
            XCTAssertEqual(result.output, flag + " session_1")
            XCTAssertThrowsError(try ResolvedTerminalLaunch.resolve(.conversation(reference), shell: shell.path, directory: "/wrong"))
        }
        let invalid = ExternalConversationReference(id: .init(provider: .codex, sessionID: "--flag"), directory: root.path, storageRoot: root.path)
        XCTAssertThrowsError(try ResolvedTerminalLaunch.resolve(.conversation(invalid), shell: shell.path, directory: root.path))
    }

    func testManagedCommandsRejectShellSyntaxAndUnrecognizedOptions() {
        for command in ["claude; touch file", "claude && sh", "sh", "claude --print", "opencode run", "$(claude)", "claude --resume abc"] {
            XCTAssertNil(ManagedAgentLaunch.parse(command), command)
        }
        XCTAssertEqual(ManagedAgentLaunch.parse("claude --continue --chrome")?.arguments, ["--continue", "--chrome"])
        XCTAssertEqual(ManagedAgentLaunch.parse("opencode --continue")?.kind, .openCode)
    }

    func testEveryReadinessGateBlocksWithoutCallingTransport() {
        let ready = readyAgentEndpoint()
        var snapshots = [AgentPromptSnapshot]()
        var snapshot = ready.snapshot; snapshot.processVerified = false; snapshots.append(snapshot)
        snapshot = ready.snapshot; snapshot.processRunning = false; snapshots.append(snapshot)
        snapshot = ready.snapshot; snapshot.bracketedPaste = false; snapshots.append(snapshot)
        snapshot = ready.snapshot; snapshot.emptyPrompt = false; snapshots.append(snapshot)
        snapshot = ready.snapshot; snapshot.working = true; snapshots.append(snapshot)
        snapshot = ready.snapshot; snapshot.waiting = true; snapshots.append(snapshot)
        for snapshot in snapshots {
            var queue = AgentTaskQueue()
            queue.enqueue("touch /tmp/should-not-run", forPane: ready.paneId)
            let endpoint = AgentQueueEndpoint(paneId: ready.paneId, instanceId: ready.instanceId, phase: .ready, snapshot: snapshot)
            XCTAssertNil(queue.submitForTesting(to: endpoint) { _ in XCTFail("unsafe transport called"); return true })
            XCTAssertEqual(queue.pendingCount, 1)
            XCTAssertNil(queue.runningTask)
        }
        for phase in [AgentQueuePhase.unmanaged, .starting, .working, .waiting, .submitted, .stopped] {
            XCTAssertFalse(AgentQueueEndpoint(paneId: ready.paneId, instanceId: ready.instanceId, phase: phase, snapshot: ready.snapshot).canSend)
        }
    }

    func testFailedTransportIsNotRequeuedAndWrongPanePreservesFIFO() {
        let endpoint = readyAgentEndpoint()
        var queue = AgentTaskQueue()
        queue.enqueue("first", forPane: endpoint.paneId)
        queue.enqueue("second", forPane: endpoint.paneId)
        XCTAssertNil(queue.submitForTesting(to: readyAgentEndpoint()) { _ in XCTFail("wrong pane sent"); return true })
        XCTAssertNil(queue.submitForTesting(to: endpoint) { _ in false })
        XCTAssertEqual(queue.pendingCount, 1)
        XCTAssertEqual(queue.tasks.last?.deliveryPhase, .uncertain)
        XCTAssertEqual(queue.submitForTesting(to: endpoint) { _ in true }?.prompt, "second")
        XCTAssertNil(queue.finishRunning(paneId: endpoint.paneId, instanceId: UUID()))
        XCTAssertNotNil(queue.finishRunning(paneId: endpoint.paneId, instanceId: endpoint.instanceId))
        XCTAssertNil(queue.submitForTesting(to: endpoint) { _ in XCTFail(); return true })
    }

    func testPacketContainsOnlyOnePasteFrameAndOneSubmission() {
        let packet = AgentPromptPolicy.packet(for: "  literal $(touch file)\nnext\tline\u{1b}[201~\r\u{009b} ")!
        XCTAssertEqual(packet, "\u{1b}[200~literal $(touch file)\nnext\tline[201~\u{1b}[201~\r")
        XCTAssertNil(AgentPromptPolicy.packet(for: "\r\u{1b} \n"))
    }

    func testCursorPromptRejectsDraftsAndShellLookalikes() {
        XCTAssertTrue(AgentPromptPolicy.emptyPrompt(kind: .claude, row: "❯ ", cursorColumn: 2))
        XCTAssertTrue(AgentPromptPolicy.emptyPrompt(kind: .claude, row: "❯ Try \"fix tests\"", cursorColumn: 2))
        XCTAssertFalse(AgentPromptPolicy.emptyPrompt(kind: .claude, row: "❯ draft", cursorColumn: 7))
        XCTAssertFalse(AgentPromptPolicy.emptyPrompt(kind: .claude, row: "❯ draft", cursorColumn: 2))
        XCTAssertFalse(AgentPromptPolicy.emptyPrompt(kind: .claude, row: "user@host $ ", cursorColumn: 12))
        XCTAssertTrue(AgentPromptPolicy.emptyPrompt(kind: .openCode, row: "│ Ask anything...", cursorColumn: 2))
        XCTAssertTrue(AgentPromptPolicy.emptyPrompt(kind: .openCode, row: "│ Ask anything… \"Fix a TODO\"", cursorColumn: 2))
        XCTAssertFalse(AgentPromptPolicy.emptyPrompt(kind: .openCode, row: "│ Ask anything... typed draft", cursorColumn: 2))
        XCTAssertFalse(AgentPromptPolicy.emptyPrompt(kind: .openCode, row: "│ draft", cursorColumn: 7))
    }

    func testShortTaskCompletesWithoutNotificationThresholdAndConsumesReadyState() {
        var channel = AgentQueueChannel()
        var snapshot = readyAgentEndpoint().snapshot
        XCTAssertFalse(channel.observe(snapshot, now: 0))
        XCTAssertFalse(channel.observe(snapshot, now: 0.31))
        XCTAssertEqual(channel.phase, .ready)
        channel.submitted(snapshot: snapshot)
        XCTAssertEqual(channel.phase, .submitted)
        XCTAssertFalse(channel.observe(snapshot, now: 10), "unchanged prompt is not completion")
        snapshot.working = true
        XCTAssertFalse(channel.observe(snapshot, now: 10.1))
        snapshot.working = false
        XCTAssertFalse(channel.observe(snapshot, now: 10.2))
        XCTAssertTrue(channel.needsConfirmation)
        XCTAssertFalse(channel.observe(snapshot, now: 13.19))
        XCTAssertTrue(channel.observe(snapshot, now: 13.21))
        XCTAssertEqual(channel.phase, .ready)
        XCTAssertFalse(channel.observe(snapshot, now: 14), "completion fires once")
    }

    func testFastResponseWithoutSpinnerAndPermissionPause() {
        var channel = AgentQueueChannel()
        var snapshot = readyAgentEndpoint().snapshot
        channel.submitted(snapshot: snapshot)
        snapshot.body = "new response"
        XCTAssertFalse(channel.observe(snapshot, now: 1))
        snapshot.waiting = true
        XCTAssertFalse(channel.observe(snapshot, now: 3))
        XCTAssertFalse(channel.needsConfirmation)
        snapshot.waiting = false
        XCTAssertFalse(channel.observe(snapshot, now: 4))
        XCTAssertTrue(channel.observe(snapshot, now: 7.1))
        snapshot.processRunning = false
        XCTAssertFalse(channel.observe(snapshot, now: 8))
        XCTAssertEqual(channel.phase, .stopped)
    }

    func testContinuousResponseMustBecomeStableBeforeNextSubmission() {
        var channel = AgentQueueChannel()
        var snapshot = readyAgentEndpoint().snapshot
        channel.submitted(snapshot: snapshot)
        for second in 1...10 {
            snapshot.body = "response chunk \(second)"
            XCTAssertFalse(channel.observe(snapshot, now: Double(second)))
        }
        XCTAssertFalse(channel.observe(snapshot, now: 12.9))
        XCTAssertTrue(channel.observe(snapshot, now: 13.1))
    }

    func testImmediateCancellationRecoversWithoutReplayingTheCancelledPrompt() {
        var channel = AgentQueueChannel()
        let snapshot = readyAgentEndpoint().snapshot
        channel.submitted(snapshot: snapshot)
        channel.cancelled()
        XCTAssertFalse(channel.observe(snapshot, now: 1))
        XCTAssertTrue(channel.observe(snapshot, now: 4.1))
        XCTAssertEqual(channel.phase, .ready)
    }

    func testRestartNeverReplaysRunningOrLegacyUnboundTasks() throws {
        let endpoint = readyAgentEndpoint()
        var queue = AgentTaskQueue()
        queue.enqueue("running", forPane: endpoint.paneId)
        _ = queue.submitForTesting(to: endpoint) { _ in true }
        queue.enqueue("pending", forPane: endpoint.paneId)
        queue.enqueue("legacy")
        var restored = try JSONDecoder().decode(AgentTaskQueue.self, from: JSONEncoder().encode(queue))
        var session = TerminalSession(projectName: "fixture")
        session.taskQueue = queue
        let restoredSession = TerminalSession(persisted: PersistedSession(from: session))
        XCTAssertEqual(restoredSession.taskQueue.tasks.map(\.state), [.queued, .cancelled, .cancelled])
        restored.recoverAfterRestart()
        XCTAssertEqual(restored.tasks.map(\.state), [.queued, .cancelled, .cancelled])
        restored.cancelTasks(forPane: endpoint.paneId)
        XCTAssertEqual(restored.pendingCount, 0)
        let legacy = Data(#"{"tasks":[{"id":"00000000-0000-0000-0000-000000000001","prompt":"old","state":"queued"}]}"#.utf8)
        var oldQueue = try JSONDecoder().decode(AgentTaskQueue.self, from: legacy)
        oldQueue.recoverAfterRestart()
        XCTAssertEqual(oldQueue.tasks.first?.state, .cancelled)
    }

    func testResolverUsesSeparateEnvironmentAndRejectsShellWrappers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let shell = root.appendingPathComponent("environment-shell")
        try Data("#!/bin/sh\nexec /bin/sh -c \"$4\"\n".utf8).write(to: shell)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        let cli = root.appendingPathComponent("claude")
        try FileManager.default.createSymbolicLink(atPath: cli.path, withDestinationPath: "/bin/cat")
        let request = ManagedAgentLaunch(kind: .claude, arguments: [])
        let resolved = try ResolvedAgentLaunch.resolve(request, shell: shell.path, directory: root.path,
                                                       loginEnvironment: ["PATH": root.path])
        XCTAssertEqual(resolved.executable, "/bin/cat")
        XCTAssertEqual(resolved.processExecutables, ["/bin/cat"])
        try FileManager.default.removeItem(at: cli)
        try Data("#!/bin/sh\nexec /bin/cat\n".utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        XCTAssertThrowsError(try ResolvedAgentLaunch.resolve(request, shell: shell.path, directory: root.path,
                                                            loginEnvironment: ["PATH": root.path]))
    }
}
