import Foundation
import Synchronization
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
        // A duration no other process has, so that pgrep finds only this child.
        let sleepSeconds = "60.\(Int.random(in: 100_000...999_999))"

        expectTimedOut { try ProcessRunner.run("/bin/sleep", [sleepSeconds], timeoutSeconds: 0.3) }

        let search = try ProcessRunner.run("/usr/bin/pgrep", ["-f", "sleep \(sleepSeconds)"])
        #expect(search.exitStatus == 1)
    }

    @Test func runKillsChildWhenTheSharedThreadPoolIsFullOfBlockedWork() {
        // More than the 64 threads the shared pool has.
        let blockedBlockCount = 100
        let release = DispatchSemaphore(value: 0)
        for _ in 0..<blockedBlockCount {
            DispatchQueue.global().async { release.wait() }
        }
        defer {
            for _ in 0..<blockedBlockCount { release.signal() }
        }

        expectTimedOut { try ProcessRunner.run("/bin/sleep", ["60"], timeoutSeconds: 0.3) }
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
        let childPID = Mutex<Int32?>(nil)

        expectTimedOut {
            try ProcessRunner.runAppendingOutput(
                "/bin/sleep", ["60"], currentDirectory: nil, logFile: directory.appending(path: "log.txt"),
                timeoutSeconds: 0.5, onLaunch: { pid in childPID.withLock { $0 = pid } })
        }

        let launchedPID = try #require(childPID.withLock { $0 })
        let signalResult = kill(launchedPID, 0)
        let signalError = errno
        #expect(signalResult == -1 && signalError == ESRCH)
    }

    @Test func relativeExecutablePathThrows() {
        #expect(throws: ProcessRunnerError.self) {
            try ProcessRunner.run("sh", ["-c", "true"])
        }
    }

    private func expectTimedOut(_ run: () throws -> some Any) {
        #expect {
            _ = try run()
        } throws: { error in
            if case ProcessRunnerError.timedOut = error { true } else { false }
        }
    }
}
