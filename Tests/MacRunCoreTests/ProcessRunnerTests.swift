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

    @Test func runKillsChildAndThrowsTimedOutWhenDeadlinePasses() throws {
        try expectKilledAtDeadline { try ProcessRunner.run("/bin/sh", $0, timeoutSeconds: 0.3) }
    }

    @Test func runKillsChildWhenTheSharedThreadPoolIsFullOfBlockedWork() throws {
        // More than the 64 threads the shared pool has.
        let blockedBlockCount = 100
        let release = DispatchSemaphore(value: 0)
        for _ in 0..<blockedBlockCount {
            DispatchQueue.global().async { release.wait() }
        }
        defer {
            for _ in 0..<blockedBlockCount { release.signal() }
        }

        try expectKilledAtDeadline { try ProcessRunner.run("/bin/sh", $0, timeoutSeconds: 0.3) }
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
        try expectKilledAtDeadline {
            try ProcessRunner.runAppendingOutput(
                "/bin/sh", $0, currentDirectory: nil, logFile: directory.appending(path: "log.txt"),
                timeoutSeconds: 0.5)
        }
    }

    @Test func relativeExecutablePathThrows() {
        #expect(throws: ProcessRunnerError.self) {
            try ProcessRunner.run("sh", ["-c", "true"])
        }
    }

    /// Gives `run` the arguments for a shell that runs for a minute and leaves a marker file only if it ends by itself.
    private func expectKilledAtDeadline(_ run: ([String]) throws -> some Any) throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appending(path: "ended-by-itself")
        // Short sleeps: one long `sleep` would outlive the killed shell and keep the output pipes open.
        let script = #"for i in $(seq 600); do sleep 0.1; done; touch "$0""#

        #expect {
            _ = try run(["-c", script, marker.path])
        } throws: { error in
            if case ProcessRunnerError.timedOut = error { true } else { false }
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }
}
