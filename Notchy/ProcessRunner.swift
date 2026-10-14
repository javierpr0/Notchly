import Foundation
import Darwin

nonisolated enum ProcessRunnerError: LocalizedError, Equatable {
    case timedOut
    case cancelled
    case outputLimitExceeded

    var errorDescription: String? {
        switch self {
        case .timedOut: return "Process exceeded its time limit."
        case .cancelled: return "Process was cancelled."
        case .outputLimitExceeded: return "Process output exceeded its size limit."
        }
    }
}

nonisolated struct ProcessResult {
    let output: String
    let errorOutput: String
    let status: Int32
}

nonisolated enum ProcessRunner {
    static func run(executable: URL, arguments: [String], directory: URL,
                    environment: [String: String]? = nil, timeout: TimeInterval = 30,
                    outputLimit: Int = 4 * 1024 * 1024,
                    isCancelled: () -> Bool = { false }) throws -> ProcessResult {
        precondition(timeout > 0 && outputLimit > 0)
        if isCancelled() { throw ProcessRunnerError.cancelled }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        if let environment { process.environment = environment }
        let pipes = [Pipe(), Pipe()]
        process.standardOutput = pipes[0]
        process.standardError = pipes[1]
        defer {
            if process.isRunning { stop(process) }
            for pipe in pipes {
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.close()
            }
        }

        var descriptors = try pipes.map { pipe -> pollfd in
            let fd = pipe.fileHandleForReading.fileDescriptor
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            return pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        }
        try process.run()
        for pipe in pipes { try pipe.fileHandleForWriting.close() }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var captured = [Data(), Data()]
        var exceededLimit = false
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        // Poll both streams instead of waiting for exit or reading one to EOF:
        // either ordering can deadlock when the other pipe fills. Nonblocking
        // reads also keep timeout effective if a descendant holds a pipe open.
        while process.isRunning || descriptors.contains(where: { $0.fd >= 0 }) {
            if isCancelled() { throw ProcessRunnerError.cancelled }
            if ProcessInfo.processInfo.systemUptime >= deadline { throw ProcessRunnerError.timedOut }
            let ready = poll(&descriptors, nfds_t(descriptors.count), 20)
            if ready < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            for index in descriptors.indices where descriptors[index].fd >= 0 && descriptors[index].revents != 0 {
                let count = buffer.withUnsafeMutableBytes {
                    Darwin.read(descriptors[index].fd, $0.baseAddress, $0.count)
                }
                if count == 0 {
                    descriptors[index].fd = -1
                } else if count > 0 {
                    let remaining = outputLimit - captured[index].count
                    captured[index].append(contentsOf: buffer.prefix(min(remaining, count)))
                    if count > remaining { exceededLimit = true }
                } else if errno != EAGAIN && errno != EINTR {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
            }
        }
        if exceededLimit { throw ProcessRunnerError.outputLimitExceeded }
        return ProcessResult(output: String(decoding: captured[0], as: UTF8.self),
                             errorOutput: String(decoding: captured[1], as: UTF8.self),
                             status: process.terminationStatus)
    }

    private static func stop(_ process: Process) {
        process.terminate()
        let deadline = ProcessInfo.processInfo.systemUptime + 0.25
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
}

nonisolated enum GitRunner {
    typealias Command = @Sendable ([String], String, [String: String]?) throws -> String

    private static let executable: URL = {
        let directories = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for directory in directories + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] {
            let candidate = URL(fileURLWithPath: directory).appendingPathComponent("git")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return URL(fileURLWithPath: "/usr/bin/git")
    }()

    static func run(_ arguments: [String], in directory: String, environment: [String: String]? = nil) throws -> String {
        var merged = ProcessInfo.processInfo.environment
        if let environment { merged.merge(environment) { _, new in new } }
        let result = try ProcessRunner.run(executable: executable, arguments: arguments,
                                           directory: URL(fileURLWithPath: directory), environment: merged,
                                           isCancelled: { Task<Never, Never>.isCancelled })
        guard result.status == 0 else {
            throw NSError(domain: "Notchly.Git", code: Int(result.status),
                          userInfo: [NSLocalizedDescriptionKey: result.errorOutput.trimmingCharacters(in: .whitespacesAndNewlines)])
        }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
