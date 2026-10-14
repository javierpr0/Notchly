import XCTest
import Darwin

@MainActor
final class ProcessRunnerTests: XCTestCase {
    private let directory = URL(fileURLWithPath: NSTemporaryDirectory())

    private func python(_ script: String, limit: Int = 4 * 1024 * 1024) throws -> ProcessResult {
        try ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                              arguments: ["-c", script], directory: directory,
                              timeout: 5, outputLimit: limit)
    }

    func testLargeStdoutAndStderrAreDrainedTogether() throws {
        let script = "import os,threading; a=threading.Thread(target=lambda: os.write(1,b'a'*2097152)); b=threading.Thread(target=lambda: os.write(2,b'b'*2097152)); a.start(); b.start(); a.join(); b.join()"
        let result = try python(script)
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output.utf8.count, 2 * 1024 * 1024)
        XCTAssertEqual(result.errorOutput.utf8.count, 2 * 1024 * 1024)
    }

    func testStderrIsDrainedEvenWhenProcessSucceeds() throws {
        let result = try python("import os; os.write(2,b'x'*2097152)")
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.errorOutput.utf8.count, 2 * 1024 * 1024)
    }

    func testNonzeroExitRetainsErrorOutput() throws {
        let result = try python("import sys; print('fixture error',file=sys.stderr); sys.exit(7)")
        XCTAssertEqual(result.status, 7)
        XCTAssertEqual(result.errorOutput, "fixture error\n")
    }

    func testOutputLimitFailsAfterDrainingInsteadOfReturningPartialOutput() {
        XCTAssertThrowsError(try python("import os; os.write(1,b'x'*2097152); os.write(2,b'y'*2097152)", limit: 1024)) {
            XCTAssertEqual($0 as? ProcessRunnerError, .outputLimitExceeded)
        }
    }

    func testTimeoutKillsAProcessThatIgnoresTermination() throws {
        let marker = directory.appendingPathComponent("notchly-process-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: marker) }
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertThrowsError(try ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                                  arguments: ["-c", "echo $$ > \"$1\"; trap '' TERM; exec /bin/sleep 30", "fixture", marker.path],
                                                  directory: directory, timeout: 0.2)) {
            XCTAssertEqual($0 as? ProcessRunnerError, .timedOut)
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
        let pid = Int32(try String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
        let deadline = Date().addingTimeInterval(1)
        while kill(pid, 0) == 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(kill(pid, 0), -1)
    }

    func testCancellationStopsARunningProcess() {
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertThrowsError(try ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sleep"),
                                                  arguments: ["30"], directory: directory,
                                                  isCancelled: { ProcessInfo.processInfo.systemUptime - start > 0.1 })) {
            XCTAssertEqual($0 as? ProcessRunnerError, .cancelled)
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
    }

    func testArgumentsRemainLiteralWithoutAShell() throws {
        let argument = "$(printf SHOULD_NOT_EXECUTE); 'quoted'\nvalue"
        let result = try ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/printf"),
                                           arguments: ["%s", argument], directory: directory)
        XCTAssertEqual(result.output, argument)
    }
}
