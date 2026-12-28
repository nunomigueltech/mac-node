import Foundation
import LiveCopyCore

public typealias JobLauncherError = DetachedProcessError

/// Runs each job as a detached process: see `DetachedProcess`.
public struct JobLauncher: Sendable {
    private let store: JobStore

    public init(store: JobStore) {
        self.store = store
    }

    /// Starts `executablePath run-job <id>` and records its pid in `runner.pid`. Does not wait for it.
    public func launch(_ id: JobID, executablePath: String) throws {
        let files = store.files(for: id)
        let processID = try DetachedProcess.spawn(
            executablePath: executablePath,
            arguments: [executablePath, "run-job", id.rawValue],
            environment: DetachedProcess.makeEnvironment(),
            logPath: files.log.path
        )
        try Data(String(processID).utf8).write(to: files.runnerPID, options: .atomic)
    }

    /// Sends `signal` to the whole process group of the job's runner (runner, xcodebuild and children).
    /// Returns whether a signal was sent. Only a runner that holds its runner lock is signalled, so a
    /// pid that was reused after the runner exited is never hit.
    @discardableResult
    public func stop(_ id: JobID, signal: Int32 = SIGTERM) throws -> Bool {
        let pidFile = store.files(for: id).runnerPID
        let recordedProcessID = try RefusedFileAccess.retrying(pidFile) {
            try DetachedProcess.readProcessID(from: pidFile)
        }
        guard let runnerProcessID = recordedProcessID,
            try LockAcquisition.tryAcquire(store.runnerLock(for: id), holder: nil) == nil
        else { return false }
        return try DetachedProcess.signalGroup(of: runnerProcessID, signal: signal)
    }
}
