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
    case packageSlot1 = "package-slot-1"
    case packageSlot2 = "package-slot-2"
    case uiCopySlot1 = "uitest-slot-1"
    case uiCopySlot2 = "uitest-slot-2"
    case uiCopySlot3 = "uitest-slot-3"
    case uiCopySlot4 = "uitest-slot-4"
    case sharedSlot1 = "shared-slot-1"
    case sharedSlot2 = "shared-slot-2"
    case sharedSlot3 = "shared-slot-3"
    case sharedSlot4 = "shared-slot-4"

    public static let simSlots: [Resource] = [.simSlot1, .simSlot2]
    public static let packageSlots: [Resource] = [.packageSlot1, .packageSlot2]
    public static let uiCopySlots: [Resource] = [.uiCopySlot1, .uiCopySlot2, .uiCopySlot3, .uiCopySlot4]
    public static let liveSlots: [Resource] = [.liveSlot1, .liveSlot2, .liveSlot3, .liveSlot4]
    /// Hidden copy slots that live sessions and UI tests take once their own are full, live sessions first.
    public static let sharedSlots: [Resource] = [.sharedSlot1, .sharedSlot2, .sharedSlot3, .sharedSlot4]
}

/// What runs a hidden copy of the app.
enum CopyUse: String {
    case live
    case uiTest = "uitest"

    /// The slots a copy of this use may take, its own ones first.
    var slots: [Resource] {
        switch self {
        case .live: Resource.liveSlots + Resource.sharedSlots
        case .uiTest: Resource.uiCopySlots + Resource.sharedSlots
        }
    }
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
    let paths: MacTestPaths

    public init(paths: MacTestPaths) {
        self.paths = paths
    }

    public func lock(for resource: Resource) -> NamedLock {
        NamedLock(
            name: resource.rawValue,
            fileURL: paths.locksDirectory.appending(path: "\(resource.rawValue).lock")
        )
    }

    /// Held by a `hidden-ui` job that has tests to run and no copy slot, so that jobs with several give one up.
    public var copySlotWanted: NamedLock {
        NamedLock(name: "uitest-slot-wanted", fileURL: paths.locksDirectory.appending(path: "uitest-slot-wanted.lock"))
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
    public static func isHeldWithoutCreatingFile(_ lock: NamedLock, report: ((String) -> Void)? = nil) -> Bool {
        do {
            let descriptor = try openFile(of: lock, flags: O_RDONLY)
            defer { close(descriptor) }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return errno == EWOULDBLOCK }
            return false
        } catch {
            return countsAsHeld(error, report: report)
        }
    }

    /// Non-blocking. Returns nil when another open file description holds the lock.
    /// With a `holder`, writes it as JSON into the lock file.
    public static func tryAcquire(_ lock: NamedLock, holder: LockHolder?) throws -> HeldLock? {
        try FileManager.default.createDirectory(
            at: lock.fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let descriptor = try openFile(of: lock, flags: O_RDWR | O_CREAT)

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

    /// Also true for a lock that macOS keeps refusing to open, so that nothing it guards is deleted or stopped on a
    /// guess. Before signalling the holder, ask `tryAcquire`, which throws in that case.
    public static func isHeld(_ lock: NamedLock, report: ((String) -> Void)? = nil) -> Bool {
        do {
            return try tryAcquire(lock, holder: nil) == nil
        } catch {
            return countsAsHeld(error, report: report)
        }
    }

    /// Whether `error` is a lasting refusal, which makes the lock count as held. It is reported, to standard error
    /// unless the caller takes it.
    private static func countsAsHeld(_ error: any Error, report: ((String) -> Void)?) -> Bool {
        guard let refusal = error as? RefusedFileAccess.LastingRefusal else { return false }
        if let report {
            report(refusal.description)
        } else {
            reportOnStandardError("mac-run: \(refusal)")
        }
        return true
    }

    private static func openFile(of lock: NamedLock, flags: Int32) throws -> Int32 {
        try RefusedFileAccess.retrying(lock.fileURL) {
            let descriptor = open(lock.fileURL.path, flags | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else { throw posixError(opening: lock) }
            return descriptor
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
