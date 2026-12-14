import Foundation

public enum Resource: String, Sendable, CaseIterable {
    case build
    case macDesktop = "mac-desktop"
    case simSlot1 = "sim-slot-1"
    case simSlot2 = "sim-slot-2"

    public static let simSlots: [Resource] = [.simSlot1, .simSlot2]
}

public struct LockHolder: Codable, Sendable, Equatable {
    public let jobID: String
    public let client: ClientKind
    public let since: Date

    public init(jobID: String, client: ClientKind, since: Date) {
        self.jobID = jobID
        self.client = client
        self.since = since
    }

    private enum CodingKeys: String, CodingKey {
        case jobID = "job_id"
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

    /// Polls until one of `candidates` (tried in order) is acquired or `deadline` passes.
    /// While waiting, `onWaiting` gets the first candidate and its holder once per poll;
    /// an error it throws ends the wait.
    public static func acquireFirst(
        of candidates: [NamedLock],
        holder: LockHolder,
        deadline: Date,
        pollInterval: TimeInterval = 1,
        onWaiting: (NamedLock, LockHolder?) throws -> Void
    ) throws -> HeldLock {
        guard let firstCandidate = candidates.first else {
            preconditionFailure("acquireFirst needs at least one candidate lock")
        }
        while true {
            for candidate in candidates {
                if let heldLock = try tryAcquire(candidate, holder: holder) {
                    return heldLock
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
