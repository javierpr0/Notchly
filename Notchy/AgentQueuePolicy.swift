import Foundation
import Darwin

nonisolated enum ManagedAgentKind: String, Codable, Sendable {
    case claude
    case openCode

    var command: String { self == .claude ? "claude" : "opencode" }
}

nonisolated struct ManagedAgentLaunch: Equatable, Sendable {
    let kind: ManagedAgentKind
    let arguments: [String]

    static func parse(_ command: String) -> ManagedAgentLaunch? {
        let words = command.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let first = words.first else { return nil }
        let kind: ManagedAgentKind
        let allowed: Set<String>
        switch first {
        case "claude":
            kind = .claude
            allowed = ["--continue", "--resume", "--chrome", "--dangerously-skip-permissions"]
        case "opencode":
            kind = .openCode
            allowed = ["--continue"]
        default: return nil
        }
        let arguments = Array(words.dropFirst())
        let flags = Array(arguments.prefix(while: allowed.contains))
        let modelArguments = Array(arguments.dropFirst(flags.count))
        let provider: AgentProvider = kind == .claude ? .claude : .openCode
        guard !flags.contains("--continue") || !flags.contains("--resume"),
              modelArguments.isEmpty || (!flags.contains("--continue") && !flags.contains("--resume")),
              AgentModelPreference.parse(modelArguments, for: provider) != nil else { return nil }
        return ManagedAgentLaunch(kind: kind, arguments: arguments)
    }
}

nonisolated enum AgentQueuePhase: String {
    case unmanaged, starting, ready, working, waiting, submitted, stopped
}

nonisolated struct AgentQueuePresentation: Equatable {
    let canEnqueue: Bool
    let hasTasks: Bool
    let persistenceUnavailable: Bool
    let deliveryPaused: Bool
    let hasRecovery: Bool

    var showsButton: Bool {
        canEnqueue || hasTasks || persistenceUnavailable || deliveryPaused || hasRecovery
    }

    var showsComposer: Bool {
        canEnqueue && !persistenceUnavailable && !deliveryPaused
    }

    var showsNeedsAgent: Bool {
        !canEnqueue && !persistenceUnavailable && !deliveryPaused
    }
}

nonisolated struct AgentPromptSnapshot {
    var processVerified: Bool
    var processRunning: Bool
    var bracketedPaste: Bool
    var emptyPrompt: Bool
    var working: Bool
    var waiting: Bool
    var body: String

    var isReady: Bool {
        processVerified && processRunning && bracketedPaste && emptyPrompt && !working && !waiting
    }
}

nonisolated struct AgentQueueEndpoint {
    let paneId: UUID
    let instanceId: UUID
    let phase: AgentQueuePhase
    let snapshot: AgentPromptSnapshot

    var canSend: Bool { phase == .ready && snapshot.isReady }
}

nonisolated struct AgentQueueChannel {
    private(set) var phase: AgentQueuePhase = .starting
    private var readySince: TimeInterval?
    private var readyBody: String?
    private var submittedBody: String?
    private var observedActivity = false
    var needsConfirmation: Bool { readySince != nil }
    static let readyDelay: TimeInterval = 0.3
    static let completionDelay: TimeInterval = 3

    mutating func observe(_ snapshot: AgentPromptSnapshot, now: TimeInterval) -> Bool {
        guard snapshot.processRunning else {
            phase = .stopped
            readySince = nil
            return false
        }
        guard snapshot.processVerified else {
            phase = .starting
            readySince = nil
            return false
        }
        if snapshot.working || snapshot.waiting {
            if submittedBody != nil { observedActivity = true }
            phase = snapshot.working ? .working : .waiting
            readySince = nil
            return false
        }
        guard snapshot.isReady else {
            phase = submittedBody == nil ? .starting : .submitted
            readySince = nil
            return false
        }
        if let submittedBody, !observedActivity && submittedBody == snapshot.body {
            phase = .submitted
            readySince = nil
            return false
        }
        phase = submittedBody == nil ? .starting : .submitted
        if readySince == nil || readyBody != snapshot.body {
            readySince = now
            readyBody = snapshot.body
        }
        let delay = submittedBody == nil ? Self.readyDelay : Self.completionDelay
        guard now - readySince! >= delay else { return false }
        let completed = submittedBody != nil
        submittedBody = nil
        observedActivity = false
        phase = .ready
        return completed
    }

    mutating func cancelled() {
        guard submittedBody != nil else { return }
        observedActivity = true
        readySince = nil
        phase = .submitted
    }

    mutating func submitted(snapshot: AgentPromptSnapshot) {
        submittedBody = snapshot.body
        observedActivity = false
        readySince = nil
        phase = .submitted
    }
}

nonisolated enum AgentPromptPolicy {
    static func emptyPrompt(kind: ManagedAgentKind, row: String, cursorColumn: Int) -> Bool {
        let characters = Array(row)
        guard cursorColumn >= 0 else { return false }
        let position = min(cursorColumn, characters.count)
        let border = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "│┃▏"))
        let before = String(characters.prefix(position)).trimmingCharacters(in: border)
        let after = String(characters.dropFirst(position)).trimmingCharacters(in: border)
        switch kind {
        case .claude:
            return before == "❯" && (after.isEmpty || (after.hasPrefix("Try \"") && after.hasSuffix("\"")))
        case .openCode:
            return before.isEmpty && (after == "Ask anything..." || after == "Ask anything…"
                || ((after.hasPrefix("Ask anything... \"") || after.hasPrefix("Ask anything… \"")) && after.hasSuffix("\"")))
        }
    }

    static func packet(for prompt: String) -> String? {
        let safe = ShellSafety.sanitizePastedText(prompt).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safe.isEmpty else { return nil }
        return TerminalPastePolicy.packet(for: safe, bracketed: true).map { $0 + "\r" }
    }
}

nonisolated enum AgentLaunchError: LocalizedError {
    case unavailable
    var errorDescription: String? { "Could not resolve a supported agent executable from the login environment." }
}

nonisolated struct AgentLaunchEnvironment {
    let variables: [String: String]

    static func resolve(shell: String, directory: String, extraEnvironment: [String: String]? = nil,
                        loginEnvironment: [String: String]? = nil) throws -> Self {
        let marker = "NOTCHLY-" + UUID().uuidString
        let command = "/usr/bin/printf '\\0\(marker)\\0'; /usr/bin/env -0; /usr/bin/printf '\\0END-\(marker)\\0'"
        let result = try ProcessRunner.run(executable: URL(fileURLWithPath: shell),
                                           arguments: ["--login", "-i", "-c", command],
                                           directory: URL(fileURLWithPath: directory), environment: loginEnvironment)
        guard result.status == 0,
              let start = result.output.range(of: "\0\(marker)\0"),
              let end = result.output.range(of: "\0END-\(marker)\0", range: start.upperBound..<result.output.endIndex) else {
            throw AgentLaunchError.unavailable
        }
        var environment: [String: String] = [:]
        for entry in result.output[start.upperBound..<end.lowerBound].split(separator: "\0") {
            guard let separator = entry.firstIndex(of: "=") else { continue }
            environment[String(entry[..<separator])] = String(entry[entry.index(after: separator)...])
        }
        for (key, value) in extraEnvironment ?? [:] where ShellSafety.isSafeEnvKey(key) {
            environment[key] = value
        }
        environment["TERM"] = "xterm-256color"
        environment["TERM_PROGRAM"] = "Apple_Terminal"
        environment["LANG"] = environment["LANG"] ?? "en_US.UTF-8"
        return Self(variables: environment)
    }

    var exported: [String] { variables.map { "\($0.key)=\($0.value)" } }

    func executable(named name: String) throws -> String {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { throw AgentLaunchError.unavailable }
        let directories = (variables["PATH"] ?? "").split(separator: ":").map(String.init)
        for directory in directories {
            let candidate = URL(fileURLWithPath: directory).appendingPathComponent(name)
            guard let path = AgentProcessProbe.canonicalExecutable(candidate.path) else { continue }
            let url = URL(fileURLWithPath: path)
            if FileManager.default.isExecutableFile(atPath: path),
               (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                return path
            }
        }
        throw AgentLaunchError.unavailable
    }

    var availableProviders: Set<AgentProvider> {
        Set(AgentProvider.allCases.filter {
            guard let path = try? executable(named: $0.executableName) else { return false }
            return !AgentProcessProbe.isShell(path)
        })
    }
}

nonisolated enum TerminalLaunchRequest: Equatable, Sendable {
    case managed(ManagedAgentLaunch)
    case provider(AgentProvider, arguments: [String])
    case conversation(ExternalConversationReference)

    static func parse(_ command: String) -> Self? {
        if let managed = ManagedAgentLaunch.parse(command) { return .managed(managed) }
        let words = command.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let name = words.first,
              let provider = AgentProvider.allCases.first(where: { $0.executableName == name && !$0.supportsManagedQueue }) else { return nil }
        let arguments = Array(words.dropFirst())
        guard arguments.starts(with: provider.defaultArguments),
              AgentModelPreference.parse(Array(arguments.dropFirst(provider.defaultArguments.count)), for: provider) != nil else { return nil }
        return .provider(provider, arguments: arguments)
    }

    var provider: AgentProvider {
        switch self {
        case .managed(let request): return request.kind == .claude ? .claude : .openCode
        case .provider(let provider, _): return provider
        case .conversation(let reference): return reference.id.provider
        }
    }

    var arguments: [String] {
        switch self {
        case .managed(let request): return request.arguments
        case .provider(_, let arguments): return arguments
        case .conversation(let reference): return reference.id.resumeArguments ?? []
        }
    }
}

nonisolated struct ResolvedAgentLaunch {
    let request: ManagedAgentLaunch
    let executable: String
    let environment: [String]
    let processExecutables: Set<String>

    static func resolve(_ request: ManagedAgentLaunch, shell: String, directory: String,
                        extraEnvironment: [String: String]? = nil,
                        loginEnvironment: [String: String]? = nil) throws -> ResolvedAgentLaunch {
        let environment = try AgentLaunchEnvironment.resolve(shell: shell, directory: directory,
                                                             extraEnvironment: extraEnvironment,
                                                             loginEnvironment: loginEnvironment)
        let path = try environment.executable(named: request.kind.command)
        guard !AgentProcessProbe.isShell(path) else { throw AgentLaunchError.unavailable }
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        let header = String(decoding: try handle.read(upToCount: 512) ?? Data(), as: UTF8.self)
        var processPaths: Set<String> = [path]
        if header.hasPrefix("#!") {
            let words = header.dropFirst(2).split(separator: "\n").first?.split(whereSeparator: { $0.isWhitespace }).map(String.init) ?? []
            guard let interpreter = words.first else { throw AgentLaunchError.unavailable }
            let name = (interpreter as NSString).lastPathComponent
            if name == "env", words.count == 2, ["node", "bun"].contains(words[1]) {
                processPaths = [try environment.executable(named: words[1])]
            } else if ["node", "bun"].contains(name), interpreter.hasPrefix("/") {
                guard let path = AgentProcessProbe.canonicalExecutable(interpreter) else { throw AgentLaunchError.unavailable }
                processPaths = [path]
            } else {
                throw AgentLaunchError.unavailable
            }
        }
        return ResolvedAgentLaunch(request: request, executable: path,
                                   environment: environment.exported,
                                   processExecutables: processPaths)
    }
}

nonisolated struct ResolvedTerminalLaunch {
    let executable: String
    let arguments: [String]
    let environment: [String]
    let managed: ResolvedAgentLaunch?

    static func resolve(_ request: TerminalLaunchRequest, shell: String, directory: String,
                        extraEnvironment: [String: String]? = nil,
                        loginEnvironment: [String: String]? = nil) throws -> Self {
        switch request {
        case .managed(let managed):
            let launch = try ResolvedAgentLaunch.resolve(managed, shell: shell, directory: directory,
                                                        extraEnvironment: extraEnvironment, loginEnvironment: loginEnvironment)
            return Self(executable: launch.executable, arguments: request.arguments,
                        environment: launch.environment, managed: launch)
        case .conversation(let reference):
            guard reference.isValid, reference.directory == directory,
                  let args = reference.id.resumeArguments else { throw AgentLaunchError.unavailable }
            let environment = try AgentLaunchEnvironment.resolve(shell: shell, directory: directory, loginEnvironment: loginEnvironment)
            let executable = try environment.executable(named: reference.id.provider.executableName)
            guard !AgentProcessProbe.isShell(executable) else { throw AgentLaunchError.unavailable }
            var variables = environment.variables
            for (key, value) in reference.storageEnvironment { variables[key] = value }
            return Self(executable: executable, arguments: args, environment: AgentLaunchEnvironment(variables: variables).exported, managed: nil)
        case .provider(let provider, _):
            let environment = try AgentLaunchEnvironment.resolve(shell: shell, directory: directory,
                                                                extraEnvironment: extraEnvironment, loginEnvironment: loginEnvironment)
            let executable = try environment.executable(named: provider.executableName)
            guard !AgentProcessProbe.isShell(executable) else { throw AgentLaunchError.unavailable }
            return Self(executable: executable, arguments: request.arguments,
                        environment: environment.exported, managed: nil)
        }
    }
}

nonisolated struct TerminalProcessIdentity: Equatable, Sendable {
    let pid: pid_t
    let executable: String

    var label: String { (executable as NSString).lastPathComponent }
}

nonisolated enum TerminalProcessActivity: Equatable, Sendable {
    case stopped
    case idleShell
    case running([TerminalProcessIdentity])
    case unknown

    var requiresConfirmation: Bool {
        switch self {
        case .running, .unknown: return true
        case .stopped, .idleShell: return false
        }
    }
}

nonisolated enum TerminalOwner: Equatable, Sendable {
    case stopped
    case shell
    case agent(AgentProvider, TerminalProcessIdentity)
    case other(TerminalProcessIdentity)
    case unknown

    var provider: AgentProvider? {
        if case .agent(let provider, _) = self { return provider }
        return nil
    }

    // Ordinary jobs can change PID on every line of a shell loop. They have
    // the same presentation state; keep exact identity for interactive gates.
    func sharesStatusIdentity(with other: Self) -> Bool {
        switch (self, other) {
        case (.shell, .shell), (.shell, .other), (.other, .shell), (.other, .other):
            return true
        default:
            return self == other
        }
    }
}

nonisolated struct TerminalStopTarget: Equatable, Sendable {
    let paneId: UUID
    let instanceId: UUID?
    let activity: TerminalProcessActivity

    static func permitsStop(confirmed: [Self], current: [Self], userApproved: Bool) -> Bool {
        guard confirmed == current, !current.contains(where: { $0.activity == .unknown }) else { return false }
        return userApproved || !current.contains(where: { $0.activity.requiresConfirmation })
    }
}

nonisolated enum AgentProcessProbe {
    static func canonicalExecutable(_ path: String) -> String? {
        // proc_pidpath reports the resolved kernel path. Foundation preserves
        // some macOS aliases such as /var even when resolving symlinks.
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func isShell(_ path: String) -> Bool {
        ["sh", "zsh", "bash", "fish", "dash", "ksh", "csh", "tcsh", "pwsh"]
            .contains((path as NSString).lastPathComponent)
    }

    private static func identity(_ pid: pid_t) -> TerminalProcessIdentity? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return TerminalProcessIdentity(pid: pid, executable: String(cString: buffer))
    }

    // KERN_PROCARGS2 is length-prefixed and contains environment entries
    // after argv. Only parse the declared argument count, never the environment.
    static func arguments(from data: Data) -> [String]? {
        guard data.count >= MemoryLayout<Int32>.size else { return nil }
        let count = data.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard count > 0, count <= 4096 else { return nil }
        let bytes = Array(data)
        var index = MemoryLayout<Int32>.size
        guard let end = bytes[index...].firstIndex(of: 0) else { return nil }
        index = end + 1
        while index < bytes.count && bytes[index] == 0 { index += 1 }
        var arguments: [String] = []
        for _ in 0..<count {
            guard index < bytes.count, let end = bytes[index...].firstIndex(of: 0) else { return nil }
            guard let argument = String(bytes: bytes[index..<end], encoding: .utf8) else { return nil }
            arguments.append(argument)
            index = end + 1
        }
        return arguments
    }

    private static func processArguments(_ pid: pid_t) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0, size <= 256 * 1024 else { return [] }
        var data = Data(count: size)
        let result = data.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }
        guard result == 0, size <= data.count else { return [] }
        return arguments(from: data.prefix(size)) ?? []
    }

    static func owner(pid: pid_t, descriptor: Int32, running: Bool) -> TerminalOwner {
        guard running else { return .stopped }
        guard pid > 0, descriptor >= 0, let foreground = identity(tcgetpgrp(descriptor)) else { return .unknown }
        var candidate = foreground
        // A CLI's transient child can become foreground. Inspect its bounded
        // parent chain rather than mistaking the child's output for a new CLI.
        for _ in 0..<8 {
            let basename = candidate.label.lowercased()
            let interpreter = ["node", "nodejs", "bun", "sh", "bash", "zsh"].contains(basename) || basename.hasPrefix("python")
            if let provider = AgentProvider.recognize(executable: candidate.executable,
                                                      arguments: interpreter ? processArguments(candidate.pid) : []) {
                return .agent(provider, candidate)
            }
            if candidate.pid == pid { break }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(candidate.pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  let parent = identity(pid_t(info.pbi_ppid)), parent.pid != candidate.pid else { break }
            candidate = parent
        }
        return foreground.pid == pid && isShell(foreground.executable) ? .shell : .other(foreground)
    }

    static func activity(pid: pid_t, descriptor: Int32, running: Bool) -> TerminalProcessActivity {
        guard running else { return .stopped }
        guard pid > 0, descriptor >= 0 else { return .unknown }
        let foreground = tcgetpgrp(descriptor)
        guard let process = identity(foreground) else { return .unknown }
        guard foreground == pid, isShell(process.executable) else {
            return .running([process])
        }

        // An idle-looking shell can still own background jobs. Bound the
        // kernel query rather than enumerating every process on the Mac.
        var children = [pid_t](repeating: 0, count: 128)
        errno = 0
        let count = proc_listchildpids(pid, &children, Int32(children.count * MemoryLayout<pid_t>.stride))
        guard count >= 0, count < children.count, errno == 0 else { return .unknown }
        let identities = children.prefix(Int(count)).compactMap(identity)
        guard identities.count == Int(count), tcgetpgrp(descriptor) == foreground else { return .unknown }
        return identities.isEmpty ? .idleShell : .running(identities.sorted { $0.pid < $1.pid })
    }

    static func foregroundShell(pid: pid_t, descriptor: Int32) -> Bool {
        guard pid > 0, descriptor >= 0, tcgetpgrp(descriptor) == pid else { return false }
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        return isShell(String(cString: buffer))
    }

    static func verified(pid: pid_t, descriptor: Int32, executables: Set<String>) -> Bool {
        guard pid > 0, descriptor >= 0, tcgetpgrp(descriptor) == pid else { return false }
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        let path = String(cString: buffer)
        return !isShell(path) && executables.contains(path)
    }
}
