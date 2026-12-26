import Foundation
import Testing

@testable import MacRunCore

@Suite struct ProcessRunnerTests {
    @Test func runCapturesStandardOutputAndExitStatus() throws {
        let output = try ProcessRunner.run("/bin/sh", ["-c", "echo hi; exit 3"])

        #expect(output.exitStatus == 3)
        #expect(String(decoding: output.standardOutput, as: UTF8.self) == "hi\n")
    }

    @Test func runCapturesStandardErrorSeparately() throws {
        let output = try ProcessRunner.run("/bin/sh", ["-c", "echo oops >&2"])

        #expect(String(decoding: output.standardError, as: UTF8.self) == "oops\n")
        #expect(output.standardOutput.isEmpty)
    }

    @Test func runDoesNotDeadlockOnOutputLargerThanPipeBuffer() throws {
        let output = try ProcessRunner.run("/bin/sh", ["-c", "head -c 300000 /dev/zero >&2; head -c 300000 /dev/zero"])

        #expect(output.standardOutput.count == 300_000)
        #expect(output.standardError.count == 300_000)
    }

    @Test func runKillsChildAndThrowsTimedOutWhenDeadlinePasses() {
        let start = Date()

        #expect(throws: ProcessRunnerError.self) {
            try ProcessRunner.run("/bin/sleep", ["5"], timeoutSeconds: 0.3)
        }
        #expect(Date().timeIntervalSince(start) < 2)
    }

    @Test func runSucceedsWhenChildFinishesBeforeTimeout() throws {
        let output = try ProcessRunner.run("/bin/sh", ["-c", "echo hi"], timeoutSeconds: 10)

        #expect(output.exitStatus == 0)
        #expect(String(decoding: output.standardOutput, as: UTF8.self) == "hi\n")
    }

    @Test func runAppendingOutputAppendsBothStreamsToExistingLog() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let logFile = directory.appending(path: "job.log")
        try Data("before\n".utf8).write(to: logFile)

        let exitStatus = try ProcessRunner.runAppendingOutput(
            "/bin/sh", ["-c", "echo out; echo err >&2"], currentDirectory: nil, logFile: logFile
        )

        #expect(exitStatus == 0)
        let log = try String(contentsOf: logFile, encoding: .utf8)
        #expect(log.hasPrefix("before\n"))
        #expect(log.contains("out\n"))
        #expect(log.contains("err\n"))
    }

    @Test func runAppendingOutputReports128PlusSignalForKilledChild() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let exitStatus = try ProcessRunner.runAppendingOutput(
            "/bin/sh", ["-c", "kill -9 $$"], currentDirectory: nil, logFile: directory.appending(path: "job.log")
        )

        #expect(exitStatus == 128 + SIGKILL)
    }

    @Test func runAppendingOutputKillsChildAndThrowsTimedOutWhenDeadlinePasses() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let started = Date()

        #expect(throws: ProcessRunnerError.self) {
            try ProcessRunner.runAppendingOutput(
                "/bin/sleep", ["60"], currentDirectory: nil, logFile: directory.appending(path: "log.txt"),
                timeoutSeconds: 0.5)
        }

        #expect(Date().timeIntervalSince(started) < 30)
    }

    @Test func relativeExecutablePathThrows() {
        #expect(throws: ProcessRunnerError.self) {
            try ProcessRunner.run("sh", ["-c", "true"])
        }
    }
}
