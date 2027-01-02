import Foundation
import XCDriverCore

/// A session keeps its records here, on the build volume, and everything `macui` or the app touches in
/// `internalDirectory`. `macui` disclaims responsibility, so it lacks sshd's Full Disk Access, and anything it
/// touches on the build volume raises a removable-volume prompt that blocks it.
struct SessionFiles: Sendable {
    let directory: URL
    /// On the internal disk, under the stage root; the keeper creates it and removes it at the end.
    let internalDirectory: URL

    var request: URL { directory.appending(path: "request.json") }
    var state: URL { directory.appending(path: "state.json") }
    var log: URL { directory.appending(path: "log.txt") }
    /// Held by the keeper for as long as it lives.
    var sessionLock: URL { directory.appending(path: "session.lock") }
    /// Held by one UI action at a time, and by the keeper while it tears the session down.
    var actionLock: URL { directory.appending(path: "action.lock") }
    /// Empty; its modification time is the time of the last activity.
    var activity: URL { directory.appending(path: "activity") }
    var endRequested: URL { directory.appending(path: "end-requested") }
    var keeperPID: URL { directory.appending(path: "keeper.pid") }
    /// Byte offset into `appOutputLog` that `logs` has already returned.
    var logsCursor: URL { directory.appending(path: "logs-cursor") }
    /// Standard output and standard error of the app under test.
    var appOutputLog: URL { internalDirectory.appending(path: "app-output.log") }
    /// The system look a live session asked for, which every later start of its app gets. A file of its own, because
    /// UI actions set it and the keeper, which rewrites `state`, would overwrite it there.
    var systemAppearance: URL { directory.appending(path: "appearance") }
    /// Whether the app last started with keyboard navigation on, which every later start gets unless it says otherwise.
    var keyboardNavigation: URL { directory.appending(path: "keyboard-navigation") }
    var pushPayload: URL { directory.appending(path: "push.json") }

    /// The XCTest driver's folder on the internal disk: its request and stop files, its products and its logs.
    var xcTestDriverDirectory: URL { internalDirectory.appending(path: "driver", directoryHint: .isDirectory) }
    var xcTestDriverProducts: URL { xcTestDriverDirectory.appending(path: "products", directoryHint: .isDirectory) }
    /// Inside the products folder, so that `xcodebuild` resolves the `__TESTROOT__` of the file itself.
    var xcTestDriverTestRun: URL { xcTestDriverProducts.appending(path: XCTestRunFile.fileName) }
    var xcTestDriverRequestFile: URL { xcTestDriverDirectory.appending(path: DriverWire.requestFileName) }
    var xcTestDriverStopFile: URL { xcTestDriverDirectory.appending(path: DriverWire.stopFileName) }
    var xcTestDriverLog: URL { xcTestDriverDirectory.appending(path: "xcodebuild.log") }
    var xcTestDriverDerivedData: URL { xcTestDriverDirectory.appending(path: "DerivedData", directoryHint: .isDirectory) }
    var xcTestDriverResultBundle: URL { xcTestDriverDirectory.appending(path: "result.xcresult") }

    /// The app data home of macOS generation `generation`, which starts at 1.
    func homeDirectory(generation: Int) -> URL {
        internalDirectory.appending(path: "home-\(generation)", directoryHint: .isDirectory)
    }

    /// The copy of a macOS app that the session runs, named like the built app.
    func appCopy(named appName: String) -> URL {
        internalDirectory.appending(path: "app", directoryHint: .isDirectory)
            .appending(path: appName, directoryHint: .isDirectory)
    }
}

extension SessionFiles {
    func writeSystemAppearance(_ mode: AppearanceMode) throws {
        try Data(mode.rawValue.utf8).write(to: systemAppearance, options: .atomic)
    }

    /// Nil until the session asks for one, and for a file that names no look.
    func readSystemAppearance() -> AppearanceMode? {
        (try? String(contentsOf: systemAppearance, encoding: .utf8)).flatMap(AppearanceMode.init(rawValue:))
    }
}

extension SessionFiles {
    func writeKeyboardNavigation(isOn: Bool) throws {
        try Data(String(isOn).utf8).write(to: keyboardNavigation, options: .atomic)
    }

    func readKeyboardNavigation() -> Bool {
        (try? String(contentsOf: keyboardNavigation, encoding: .utf8)) == String(true)
    }
}

enum SessionStoreError: Error, CustomStringConvertible {
    case notFound(SessionID)

    var description: String {
        switch self {
        case .notFound(let id): "Session \(id) does not exist"
        }
    }
}

/// Session directories are never deleted: lock files and logs stay for inspection. The internal folder of a
/// session is deleted when the session ends.
struct SessionStore: Sendable {
    /// A new `starting` session gets this long to start its keeper before it counts as dead.
    static let keeperStartGraceSeconds: TimeInterval = 30

    private let paths: MacTestPaths

    init(paths: MacTestPaths) {
        self.paths = paths
    }

    func files(for id: SessionID) -> SessionFiles {
        SessionFiles(
            directory: paths.sessionDirectory(id: id.rawValue),
            internalDirectory: paths.sessionStageDirectory(id: id.rawValue))
    }

    func exists(_ id: SessionID) -> Bool {
        FileManager.default.fileExists(atPath: files(for: id).directory.path)
    }

    /// Creates the session as `starting`, with its keeper not started yet.
    func create(_ request: SessionRequest, app: SessionApp, now: Date) throws -> SessionID {
        try FileManager.default.createDirectory(at: paths.sessionsDirectory, withIntermediateDirectories: true)
        var id = SessionID.generate(now: now)
        while exists(id) {
            id = SessionID.generate(now: now)
        }

        let files = files(for: id)
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: false)
        try ContractJSON.write(request, to: files.request)
        let status = SessionStatus(
            state: .starting, message: "Starting", updatedAt: now, startedAt: now, target: request.target, app: app)
        try writeStatus(status, for: id)
        try Data().write(to: files.log)
        return id
    }

    func readRequest(_ id: SessionID) throws -> SessionRequest {
        try read(SessionRequest.self, from: files(for: id).request, of: id)
    }

    func writeStatus(_ status: SessionStatus, for id: SessionID) throws {
        try ContractJSON.write(status, to: files(for: id).state)
    }

    /// The status exactly as the keeper last wrote it, without any derivation.
    func readStoredStatus(_ id: SessionID) throws -> SessionStatus {
        try read(SessionStatus.self, from: files(for: id).state, of: id)
    }

    /// Reports a session whose keeper died without writing `ended` as ended with `keeper_died`. Never writes.
    func readStatus(_ id: SessionID, now: Date) throws -> SessionStatus {
        let storedStatus = try readStoredStatus(id)
        if storedStatus.state == .ended || isKeeperAlive(id) {
            return storedStatus
        }
        let isWithinKeeperStartGrace =
            storedStatus.state == .starting
            && now.timeIntervalSince(storedStatus.updatedAt) < Self.keeperStartGraceSeconds
        if isWithinKeeperStartGrace {
            return storedStatus
        }
        var diedStatus = storedStatus
        diedStatus.state = .ended
        diedStatus.endReason = .keeperDied
        diedStatus.message = SessionEndReason.keeperDied.message()
        diedStatus.updatedAt = now
        return diedStatus
    }

    /// Removes the internal folder of the session through `ConfinedDeletion`; nothing to do when it is not there.
    func deleteInternalFiles(of id: SessionID) throws {
        guard FileManager.default.fileExists(atPath: paths.stageRoot.path(percentEncoded: false)) else { return }
        let stageDeletion = try ConfinedDeletion(root: paths.stageRoot)
        _ = try stageDeletion.moveToTrash(MacTestPaths.sessionStageRelativePath(id: id.rawValue))
        try stageDeletion.emptyTrash()
    }

    func appendLog(_ line: String, to id: SessionID) throws {
        try LogFile.appendLine(line, to: files(for: id).log)
    }

    // MARK: Activity and end requests

    func touchActivity(_ id: SessionID, now: Date) throws {
        let activityFile = files(for: id).activity
        if !FileManager.default.fileExists(atPath: activityFile.path) {
            try Data().write(to: activityFile)
        }
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: activityFile.path)
    }

    /// The time of the last activity, or nil when the session has had none.
    func readLastActivity(of id: SessionID) -> Date? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: files(for: id).activity.path)
        return attributes?[.modificationDate] as? Date
    }

    func requestEnd(_ id: SessionID) throws {
        try Data().write(to: files(for: id).endRequested)
    }

    func isEndRequested(_ id: SessionID) -> Bool {
        FileManager.default.fileExists(atPath: files(for: id).endRequested.path)
    }

    // MARK: Locks

    func sessionLock(for id: SessionID) -> NamedLock {
        NamedLock(name: "session \(id)", fileURL: files(for: id).sessionLock)
    }

    func actionLock(for id: SessionID) -> NamedLock {
        NamedLock(name: "actions of session \(id)", fileURL: files(for: id).actionLock)
    }

    /// The live keeper holds `session.lock`. flock belongs to the open file description, so this is
    /// also correct when asked from inside the keeper itself.
    func isKeeperAlive(_ id: SessionID) -> Bool {
        LockAcquisition.isHeld(sessionLock(for: id))
    }

    func listSessionIDs() throws -> [SessionID] {
        guard FileManager.default.fileExists(atPath: paths.sessionsDirectory.path) else { return [] }
        let entryNames = try FileManager.default.contentsOfDirectory(atPath: paths.sessionsDirectory.path)
        return entryNames.compactMap { SessionID(validating: $0) }.sorted()
    }

    /// The internal folders of the live sessions whose keeper is alive. A session whose target cannot be read counts
    /// as live: a folder left out here has its processes stopped as leftovers.
    func listRunningLiveSessionDirectories() -> [URL] {
        let ids = (try? listSessionIDs()) ?? []
        return ids.filter { id in
            let target = (try? readRequest(id))?.target
            return (target == .live || target == nil) && isKeeperAlive(id)
        }
            .map { files(for: $0).internalDirectory }
    }

    private func read<Value: Decodable>(_ type: Value.Type, from file: URL, of id: SessionID) throws -> Value {
        guard let value = try ContractJSON.readIfPresent(type, from: file) else {
            throw SessionStoreError.notFound(id)
        }
        return value
    }
}
