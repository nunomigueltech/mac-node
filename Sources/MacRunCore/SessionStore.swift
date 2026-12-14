import Foundation

public struct SessionFiles: Sendable {
    public let directory: URL

    public var request: URL { directory.appending(path: "request.json") }
    public var state: URL { directory.appending(path: "state.json") }
    public var log: URL { directory.appending(path: "log.txt") }
    /// Held by the keeper for as long as it lives.
    public var sessionLock: URL { directory.appending(path: "session.lock") }
    /// Held by one UI action at a time, and by the keeper while it tears the session down.
    public var actionLock: URL { directory.appending(path: "action.lock") }
    /// Empty; its modification time is the time of the last activity.
    public var activity: URL { directory.appending(path: "activity") }
    public var endRequested: URL { directory.appending(path: "end-requested") }
    public var keeperPID: URL { directory.appending(path: "keeper.pid") }
    /// Byte offset into `appOutputLog` that `logs` has already returned.
    public var logsCursor: URL { directory.appending(path: "logs-cursor") }
    /// Standard output and standard error of the app under test.
    public var appOutputLog: URL { directory.appending(path: "app-output.log") }
    public var pushPayload: URL { directory.appending(path: "push.json") }

    /// The app data home of macOS generation `generation`, which starts at 1.
    public func homeDirectory(generation: Int) -> URL {
        directory.appending(path: "home-\(generation)", directoryHint: .isDirectory)
    }
}

public enum SessionStoreError: Error, CustomStringConvertible {
    case notFound(SessionID)

    public var description: String {
        switch self {
        case .notFound(let id): "Session \(id) does not exist"
        }
    }
}

/// Session directories are never deleted: lock files and logs stay for inspection.
public struct SessionStore: Sendable {
    /// A new `starting` session gets this long to start its keeper before it counts as dead.
    public static let keeperStartGraceSeconds: TimeInterval = 30

    private let paths: MacTestPaths

    public init(paths: MacTestPaths) {
        self.paths = paths
    }

    public func files(for id: SessionID) -> SessionFiles {
        SessionFiles(directory: paths.sessionDirectory(id: id.rawValue))
    }

    public func exists(_ id: SessionID) -> Bool {
        FileManager.default.fileExists(atPath: files(for: id).directory.path)
    }

    /// Creates the session as `starting`, with its keeper not started yet.
    public func create(_ request: SessionRequest, app: SessionApp, now: Date) throws -> SessionID {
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

    public func readRequest(_ id: SessionID) throws -> SessionRequest {
        try read(SessionRequest.self, from: files(for: id).request, of: id)
    }

    public func writeStatus(_ status: SessionStatus, for id: SessionID) throws {
        try ContractJSON.write(status, to: files(for: id).state)
    }

    /// The status exactly as the keeper last wrote it, without any derivation.
    public func readStoredStatus(_ id: SessionID) throws -> SessionStatus {
        try read(SessionStatus.self, from: files(for: id).state, of: id)
    }

    /// Reports a session whose keeper died without writing `ended` as ended with `keeper_died`. Never writes.
    public func readStatus(_ id: SessionID, now: Date) throws -> SessionStatus {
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
        diedStatus.message = "Session keeper exited without finishing"
        diedStatus.updatedAt = now
        return diedStatus
    }

    public func appendLog(_ line: String, to id: SessionID) throws {
        try LogFile.appendLine(line, to: files(for: id).log)
    }

    // MARK: Activity and end requests

    public func touchActivity(_ id: SessionID, now: Date) throws {
        let activityFile = files(for: id).activity
        if !FileManager.default.fileExists(atPath: activityFile.path) {
            try Data().write(to: activityFile)
        }
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: activityFile.path)
    }

    /// The time of the last activity, or nil when the session has had none.
    public func readLastActivity(of id: SessionID) -> Date? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: files(for: id).activity.path)
        return attributes?[.modificationDate] as? Date
    }

    public func requestEnd(_ id: SessionID) throws {
        try Data().write(to: files(for: id).endRequested)
    }

    public func isEndRequested(_ id: SessionID) -> Bool {
        FileManager.default.fileExists(atPath: files(for: id).endRequested.path)
    }

    // MARK: Locks

    public func sessionLock(for id: SessionID) -> NamedLock {
        NamedLock(name: "session \(id)", fileURL: files(for: id).sessionLock)
    }

    public func actionLock(for id: SessionID) -> NamedLock {
        NamedLock(name: "actions of session \(id)", fileURL: files(for: id).actionLock)
    }

    /// The live keeper holds `session.lock`. flock belongs to the open file description, so this is
    /// also correct when asked from inside the keeper itself.
    public func isKeeperAlive(_ id: SessionID) -> Bool {
        LockAcquisition.isHeld(sessionLock(for: id))
    }

    public func listSessionIDs() throws -> [SessionID] {
        guard FileManager.default.fileExists(atPath: paths.sessionsDirectory.path) else { return [] }
        let entryNames = try FileManager.default.contentsOfDirectory(atPath: paths.sessionsDirectory.path)
        return entryNames.compactMap { SessionID(validating: $0) }.sorted()
    }

    private func read<Value: Decodable>(_ type: Value.Type, from file: URL, of id: SessionID) throws -> Value {
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw SessionStoreError.notFound(id)
        }
        return try ContractJSON.read(type, from: file)
    }
}
