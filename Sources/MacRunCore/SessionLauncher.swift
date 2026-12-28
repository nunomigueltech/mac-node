import Foundation
import LiveCopyCore

/// Runs each session keeper as a detached process: see `DetachedProcess`.
struct SessionLauncher: Sendable {
    private let store: SessionStore

    init(store: SessionStore) {
        self.store = store
    }

    /// Starts `executablePath run-session <id>` and records its pid in `keeper.pid`. Does not wait for it.
    func launch(_ id: SessionID, executablePath: String) throws {
        let files = store.files(for: id)
        let processID = try DetachedProcess.spawn(
            executablePath: executablePath,
            arguments: [executablePath, "run-session", id.rawValue],
            environment: DetachedProcess.makeEnvironment(),
            logPath: files.log.path
        )
        try Data(String(processID).utf8).write(to: files.keeperPID, options: .atomic)
    }

    /// Sends `signal` to the whole process group of the session's keeper. Returns whether a signal was sent.
    /// Only a keeper that holds `session.lock` is signalled, so a pid that was reused after the keeper
    /// exited is never hit.
    @discardableResult
    func stop(_ id: SessionID, signal: Int32 = SIGTERM) throws -> Bool {
        let pidFile = store.files(for: id).keeperPID
        let recordedProcessID = try RefusedFileAccess.retrying(pidFile) {
            try DetachedProcess.readProcessID(from: pidFile)
        }
        guard let keeperProcessID = recordedProcessID,
            try LockAcquisition.tryAcquire(store.sessionLock(for: id), holder: nil) == nil
        else { return false }
        return try DetachedProcess.signalGroup(of: keeperProcessID, signal: signal)
    }
}
