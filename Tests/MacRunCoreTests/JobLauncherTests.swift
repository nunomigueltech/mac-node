import Foundation
import LiveCopyCore
import Testing

@testable import MacRunCore

private let submittedAt = Date(timeIntervalSince1970: 1_700_000_000)

private func makeJob(in store: JobStore) throws -> JobID {
    try store.create(
        JobRequest(
            workspaceID: "0123456789abcdef",
            action: .build,
            platform: .macos,
            kind: nil,
            subdir: nil,
            workspaceFile: nil,
            project: nil,
            scheme: nil,
            device: nil,
            only: [],
            includePerformance: false,
            client: .agent,
            lockWaitSeconds: 60,
            submittedAt: submittedAt
        ),
        now: submittedAt
    )
}

private func waitForFile(_ file: URL, timeout: TimeInterval) -> String? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let contents = try? String(contentsOf: file, encoding: .utf8), !contents.isEmpty {
            return contents
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
    return nil
}

/// A stand-in for `mac-run`: records how it was started, then sleeps until it receives SIGTERM.
private struct FakeRunner {
    let root: URL
    let script: URL
    let argumentsFile: URL
    let contextFile: URL
    let readyFile: URL
    let terminatedFile: URL

    init(root: URL) throws {
        self.root = root
        script = root.appending(path: "fake-mac-run.sh")
        argumentsFile = root.appending(path: "arguments.txt")
        contextFile = root.appending(path: "context.txt")
        readyFile = root.appending(path: "ready.txt")
        terminatedFile = root.appending(path: "terminated.txt")
        let source = """
            #!/bin/sh
            echo "$@" > '\(argumentsFile.path)'
            echo "$PWD $PATH $HOME" > '\(contextFile.path)'
            trap 'echo terminated > "\(terminatedFile.path)"; exit 0' TERM
            echo ready > '\(readyFile.path)'
            sleep 30 &
            wait
            """
        try source.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    /// Waits until the script has installed its signal handler.
    func waitUntilReady() -> Bool {
        waitForFile(readyFile, timeout: 10) != nil
    }
}

private func readRunnerProcessID(_ store: JobStore, _ id: JobID) throws -> pid_t {
    let text = try String(contentsOf: store.files(for: id).runnerPID, encoding: .utf8)
    return try #require(pid_t(text))
}

/// Kills whatever the test started and reaps it, so no child is left running or zombied.
private func cleanUpRunner(_ store: JobStore, _ id: JobID) {
    guard let text = try? String(contentsOf: store.files(for: id).runnerPID, encoding: .utf8),
        let processID = pid_t(text)
    else { return }
    kill(-processID, SIGKILL)
    waitpid(processID, nil, 0)
}

@Suite struct JobLauncherTests {
    @Test func launchRunsExecutableWithRunJobArgumentsAndMinimalEnvironment() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(paths: makeTestPaths(root: root))
        let id = try makeJob(in: store)
        let runner = try FakeRunner(root: root)
        defer { cleanUpRunner(store, id) }

        try JobLauncher(store: store).launch(id, executablePath: runner.script.path)

        #expect(runner.waitUntilReady())
        #expect(try String(contentsOf: runner.argumentsFile, encoding: .utf8) == "run-job \(id)\n")
        let context = try String(contentsOf: runner.contextFile, encoding: .utf8)
        #expect(context.hasPrefix("/ /usr/bin:/bin:/usr/sbin:/sbin "))
        #expect(context.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(NSHomeDirectory()))
    }

    @Test func launchedRunnerIsItsOwnSessionLeaderAndItsPidIsRecorded() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(paths: makeTestPaths(root: root))
        let id = try makeJob(in: store)
        let runner = try FakeRunner(root: root)
        defer { cleanUpRunner(store, id) }

        try JobLauncher(store: store).launch(id, executablePath: runner.script.path)

        #expect(runner.waitUntilReady())
        let processID = try readRunnerProcessID(store, id)
        #expect(processID > 1)
        #expect(getsid(processID) == processID)
        #expect(getsid(processID) != getsid(0))
    }

    @Test func launchAppendsRunnerOutputToJobLog() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(paths: makeTestPaths(root: root))
        let id = try makeJob(in: store)
        try store.appendLog("existing line", to: id)
        let script = root.appending(path: "talkative.sh")
        try "#!/bin/sh\necho to-stdout\necho to-stderr >&2\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        defer { cleanUpRunner(store, id) }

        try JobLauncher(store: store).launch(id, executablePath: script.path)

        let deadline = Date().addingTimeInterval(10)
        var log = ""
        while Date() < deadline, !(log.contains("to-stdout") && log.contains("to-stderr")) {
            Thread.sleep(forTimeInterval: 0.1)
            log = try store.readLog(id, fromOffset: 0, maxBytes: 10_000).text
        }
        #expect(log.hasPrefix("existing line\n"))
        #expect(log.contains("to-stdout"))
        #expect(log.contains("to-stderr"))
    }

    @Test func launchThrowsWhenExecutableDoesNotExist() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(paths: makeTestPaths(root: root))
        let id = try makeJob(in: store)

        #expect(throws: JobLauncherError.self) {
            try JobLauncher(store: store).launch(id, executablePath: root.appending(path: "missing").path)
        }
    }

    @Test func stopReturnsFalseWhenRunnerLockIsNotHeld() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(paths: makeTestPaths(root: root))
        let id = try makeJob(in: store)
        let runner = try FakeRunner(root: root)
        defer { cleanUpRunner(store, id) }
        let launcher = JobLauncher(store: store)
        try launcher.launch(id, executablePath: runner.script.path)
        #expect(runner.waitUntilReady())

        #expect(try launcher.stop(id) == false)
        #expect(!FileManager.default.fileExists(atPath: runner.terminatedFile.path))
    }

    @Test func stopReturnsFalseWhenJobWasNeverLaunched() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(paths: makeTestPaths(root: root))
        let id = try makeJob(in: store)

        #expect(try JobLauncher(store: store).stop(id) == false)
    }

    @Test func stopSignalsRunnerProcessGroupWhileRunnerLockIsHeld() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(paths: makeTestPaths(root: root))
        let id = try makeJob(in: store)
        let runner = try FakeRunner(root: root)
        defer { cleanUpRunner(store, id) }
        let launcher = JobLauncher(store: store)
        try launcher.launch(id, executablePath: runner.script.path)
        #expect(runner.waitUntilReady())
        let heldLock = try LockAcquisition.tryAcquire(store.runnerLock(for: id), holder: nil)
        defer { heldLock?.release() }
        #expect(heldLock != nil)

        #expect(try launcher.stop(id) == true)

        #expect(waitForFile(runner.terminatedFile, timeout: 10) == "terminated\n")
    }
}
