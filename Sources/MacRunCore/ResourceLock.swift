import Foundation

public enum Resource: String, Sendable, CaseIterable {
    case build
    case macDesktop = "mac-desktop"
    case simSlot1 = "sim-slot-1"
    case simSlot2 = "sim-slot-2"
    case liveSlot1 = "live-slot-1"
    case liveSlot2 = "live-slot-2"
    case liveSlot3 = "live-slot-3"
    case liveSlot4 = "live-slot-4"

    public static let simSlots: [Resource] = [.simSlot1, .simSlot2]
    public static let liveSlots: [Resource] = [.liveSlot1, .liveSlot2, .liveSlot3, .liveSlot4]
}

/// Who holds a lock: a job runner or a UI session keeper. The JSON carries `job_id` or `session_id`, never both.
public struct LockHolder: Codable, Sendable, Equatable {
    public enum Owner: Sendable, Equatable {
        case job(id: String)
        case session(id: String)

        public var id: String {
            switch self {
            case .job(let id), .session(let id): id
            }
        }

        /// "job" or "session", for messages.
        public var kind: String {
            switch self {
            case .job: "job"
            case .session: "session"
            }
        }
    }

    public let owner: Owner
    public let client: ClientKind
    public let since: Date

    public init(owner: Owner, client: ClientKind, since: Date) {
        self.owner = owner
        self.client = client
        self.since = since
    }

    public init(jobID: String, client: ClientKind, since: Date) {
        self.init(owner: .job(id: jobID), client: client, since: since)
    }

    public init(sessionID: String, client: ClientKind, since: Date) {
        self.init(owner: .session(id: sessionID), client: client, since: since)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let jobID = try container.decodeIfPresent(String.self, forKey: .jobID) {
            owner = .job(id: jobID)
        } else if let sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID) {
            owner = .session(id: sessionID)
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.jobID,
                .init(codingPath: decoder.codingPath, debugDescription: "A lock holder needs job_id or session_id"))
        }
        client = try container.decode(ClientKind.self, forKey: .client)
        since = try container.decode(Date.self, forKey: .since)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch owner {
        case .job(let id): try container.encode(id, forKey: .jobID)
        case .session(let id): try container.encode(id, forKey: .sessionID)
        }
        try container.encode(client, forKey: .client)
        try container.encode(since, forKey: .since)
    }

    /// For messages, e.g. "ci job 20261214-093000-a1b2c3 since 14:02" or "agent session ... since 14:02".
    public var summary: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "HH:mm"
        return "\(client.rawValue) \(owner.kind) \(owner.id) since \(formatter.string(from: since))"
    }

    private enum CodingKeys: String, CodingKey {
        case jobID = "job_id"
        case sessionID = "session_id"
        case client
        case since
    }
}

public struct NamedLock: Sendable, Equatable {
    /// What users see in messages, e.g. "build" or "workspace 1a2b".
    public let name: String
    public let fileURL: URL

    public init(name: String, fileURL: URL) {
        self.name = name
        self.fileURL = fileURL
    }
}

/// Holds a flock until released or deallocated. The kernel also drops it when the process dies.
public final class HeldLock: @unchecked Sendable {
    public let lock: NamedLock
    private let stateLock = NSLock()
    private var fileDescriptor: Int32?

    fileprivate init(lock: NamedLock, fileDescriptor: Int32) {
        self.lock = lock
        self.fileDescriptor = fileDescriptor
    }

    deinit {
        release()
    }

    public func release() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let descriptor = fileDescriptor else { return }
        close(descriptor)
        fileDescriptor = nil
    }
}

public enum LockError: Error, Equatable {
    case timedOut(lockName: String, holder: LockHolder?)
}

public struct LockTable: Sendable {
    private let paths: MacTestPaths

    public init(paths: MacTestPaths) {
        self.paths = paths
    }

    public func lock(for resource: Resource) -> NamedLock {
        NamedLock(
            name: resource.rawValue,
            fileURL: paths.locksDirectory.appending(path: "\(resource.rawValue).lock")
        )
    }

    public func workspaceLock(workspaceID: String) -> NamedLock {
        NamedLock(
            name: "workspace \(workspaceID)",
            fileURL: paths.workspaceDirectory(id: workspaceID).appending(path: ".job.lock")
        )
    }
}

/// Lock files are never deleted: flock state lives in the kernel, the file only carries the holder JSON.
public enum LockAcquisition {
    /// Like `isHeld`, but asks the kernel without creating the lock file, so that a dry run leaves no trace.
    public static func isHeldWithoutCreatingFile(_ lock: NamedLock) -> Bool {
        let descriptor = open(lock.fileURL.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return errno == EWOULDBLOCK }
        return false
    }

    /// Non-blocking. Returns nil when another open file description holds the lock.
    /// With a `holder`, writes it as JSON into the lock file.
    public static func tryAcquire(_ lock: NamedLock, holder: LockHolder?) throws -> HeldLock? {
        try FileManager.default.createDirectory(
            at: lock.fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let descriptor = open(lock.fileURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw posixError(opening: lock) }

        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let failureCode = errno
            close(descriptor)
            if failureCode == EWOULDBLOCK { return nil }
            throw posixError(code: failureCode, lock: lock)
        }

        let heldLock = HeldLock(lock: lock, fileDescriptor: descriptor)
        if let holder {
            try write(holder, to: descriptor, lock: lock)
        }
        return heldLock
    }

    /// A shared lock that leaves no holder record, for a short turn that only an exclusive holder forbids.
    /// Nil while someone holds the lock exclusively.
    static func tryAcquireShared(_ lock: NamedLock) throws -> HeldLock? {
        try FileManager.default.createDirectory(
            at: lock.fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let descriptor = open(lock.fileURL.path, O_RDONLY | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw posixError(opening: lock) }
        guard flock(descriptor, LOCK_SH | LOCK_NB) == 0 else {
            let failureCode = errno
            close(descriptor)
            if failureCode == EWOULDBLOCK { return nil }
            throw posixError(code: failureCode, lock: lock)
        }
        return HeldLock(lock: lock, fileDescriptor: descriptor)
    }

    /// Polls until one of `candidates` (tried in order) is acquired or `deadline` passes.
    /// A pass tries the candidates only when `isTurn` is true. While waiting, `onWaiting` gets the first
    /// candidate and its holder once per poll; an error either closure throws ends the wait.
    public static func acquireFirst(
        of candidates: [NamedLock],
        holder: LockHolder,
        deadline: Date,
        pollInterval: TimeInterval = 1,
        isTurn: () throws -> Bool = { true },
        onWaiting: (NamedLock, LockHolder?) throws -> Void
    ) throws -> HeldLock {
        guard let firstCandidate = candidates.first else {
            preconditionFailure("acquireFirst needs at least one candidate lock")
        }
        while true {
            if try isTurn() {
                for candidate in candidates {
                    if let heldLock = try tryAcquire(candidate, holder: holder) {
                        return heldLock
                    }
                }
            }
            let firstCandidateHolder = currentHolder(of: firstCandidate)
            if Date() >= deadline {
                throw LockError.timedOut(lockName: firstCandidate.name, holder: firstCandidateHolder)
            }
            try onWaiting(firstCandidate, firstCandidateHolder)
            Thread.sleep(forTimeInterval: pollInterval)
        }
    }

    /// Polls until `lock` is acquired; throws `LockError.timedOut` after `waitSeconds`.
    static func acquire(
        _ lock: NamedLock, holder: LockHolder, waitSeconds: TimeInterval, pollInterval: TimeInterval
    ) throws -> HeldLock {
        try acquireFirst(
            of: [lock], holder: holder, deadline: Date().addingTimeInterval(waitSeconds),
            pollInterval: pollInterval, onWaiting: { _, _ in })
    }

    /// Nil if nobody holds the lock, or if the holder JSON is unreadable.
    public static func currentHolder(of lock: NamedLock) -> LockHolder? {
        guard isHeld(lock) else { return nil }
        guard let json = try? Data(contentsOf: lock.fileURL) else { return nil }
        return try? makeDecoder().decode(LockHolder.self, from: json)
    }

    public static func isHeld(_ lock: NamedLock) -> Bool {
        do {
            return try tryAcquire(lock, holder: nil) == nil
        } catch {
            return false
        }
    }

    private static func write(_ holder: LockHolder, to descriptor: Int32, lock: NamedLock) throws {
        let json = try makeEncoder().encode(holder)
        guard ftruncate(descriptor, 0) == 0 else { throw posixError(code: errno, lock: lock) }
        let bytesWritten = json.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, 0) }
        guard bytesWritten == json.count else { throw posixError(code: errno, lock: lock) }
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func posixError(opening lock: NamedLock) -> NSError {
        posixError(code: errno, lock: lock)
    }

    private static func posixError(code: Int32, lock: NamedLock) -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Lock '\(lock.name)' at \(lock.fileURL.path) failed: \(String(cString: strerror(code)))"
            ]
        )
    }
}
