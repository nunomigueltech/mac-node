import Foundation
import UICore

/// Whether a recorded app process may be terminated: only when it still is the app the session started.
/// A pid that was reused by another program must never be touched, so any mismatch leaves it running.
enum DeadSessionSweep {
    enum Verdict: Equatable {
        case terminate
        case leaveRunning(reason: String)
    }

    /// `observed` is nil when no process has the recorded pid. The three checks (pid running, bundle id,
    /// executable inside the app path) are the ones macui repeats before it terminates anything.
    static func decide(recorded: ExpectedTarget, observed: ObservedProcess?) -> Verdict {
        do {
            try TargetGuard.checkIdentity(of: observed, expected: recorded)
            return .terminate
        } catch {
            return .leaveRunning(reason: "\(error)")
        }
    }
}

/// Looks at a running process without AppKit: its executable's real path, and the bundle identifier of the
/// nearest `.app` around it.
enum ProcessObserver {
    private static let maximumPathLength = 4096

    static func observe(pid: Int32) -> ObservedProcess? {
        var buffer = [CChar](repeating: 0, count: maximumPathLength)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let pathBytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let executable = URL(filePath: String(decoding: pathBytes, as: UTF8.self)).resolvingSymlinksInPath()
        return ObservedProcess(
            pid: pid,
            bundleID: enclosingApp(of: executable).flatMap(readBundleIdentifier),
            executablePath: executable.path)
    }

    static func enclosingApp(of executable: URL) -> URL? {
        var directory = executable.deletingLastPathComponent()
        while directory.path != "/" {
            if directory.pathExtension == "app" { return directory }
            directory = directory.deletingLastPathComponent()
        }
        return nil
    }

    private static func readBundleIdentifier(ofApp appURL: URL) -> String? {
        let infoPlist = BuiltAppLocation.infoPlistURL(ofApp: appURL, platform: .macos)
        guard let data = try? Data(contentsOf: infoPlist) else { return nil }
        return (try? BuiltAppLocation.parseInfoPlist(data, appPath: appURL.path))?.bundleID
    }
}

/// Marks sessions whose keeper died as ended, and stops their macOS app when it is certainly still theirs.
/// iOS simulator copies are left to the pool's own stale sweep.
struct DeadSessionSweeper {
    let store: SessionStore
    let appControl: AppControl
    let now: @Sendable () -> Date
    let observeProcess: @Sendable (Int32) -> ObservedProcess?
    let report: @Sendable (String) -> Void

    /// Returns the sessions it ended.
    @discardableResult
    func sweepAll() throws -> [SessionID] {
        var endedSessions: [SessionID] = []
        for id in try store.listSessionIDs() {
            do {
                if try sweep(id) { endedSessions.append(id) }
            } catch {
                report("Cannot sweep session \(id): \(describeForUser(error))")
            }
        }
        return endedSessions
    }

    /// Does nothing unless the session is not recorded as ended while its keeper is gone.
    /// Returns whether it ended the session.
    @discardableResult
    func sweep(_ id: SessionID) throws -> Bool {
        let stored: SessionStatus
        do {
            stored = try store.readStoredStatus(id)
        } catch SessionStoreError.notFound {
            return false  // A session being created has its directory before its files.
        }
        guard stored.state != .ended else { return false }
        let derived = try store.readStatus(id, now: now())
        guard derived.state == .ended else { return false }

        if stored.target == .mac { terminateLeftoverApp(of: stored, id: id) }
        deleteInternalFiles(of: id)
        try store.writeStatus(derived, for: id)
        try? store.appendLog("[mac-run] Swept: \(SessionEndReason.keeperDied.message())", to: id)
        return true
    }

    /// A dead keeper's app copy is freed now, not only by the nightly gc: the next session start or reap needs the space.
    private func deleteInternalFiles(of id: SessionID) {
        do {
            try store.deleteInternalFiles(of: id)
        } catch {
            report("Could not delete the files of dead session \(id) on the internal disk: \(describeForUser(error))")
        }
    }

    private func terminateLeftoverApp(of stored: SessionStatus, id: SessionID) {
        guard let pid = stored.app.pid else { return }
        let recorded = ExpectedTarget(pid: pid, bundleID: stored.app.bundleID, appPath: stored.app.path)
        switch DeadSessionSweep.decide(recorded: recorded, observed: observeProcess(pid)) {
        case .terminate:
            do {
                try appControl.terminateMacApp(stored.app)
            } catch {
                report("Could not stop the app of dead session \(id): \(describeForUser(error))")
            }
        case .leaveRunning(let reason):
            report("Leaving process \(pid) of dead session \(id) alone: \(reason)")
        }
    }
}
