import Foundation

/// A job or a UI session that waits for one of `lockNames`. Its place in the line follows `isAhead(of:)`.
public struct LockWaiter: Sendable, Equatable, Encodable {
    public let owner: LockHolder.Owner
    public let client: ClientKind
    public let submittedAt: Date
    public let lockNames: [String]

    public init(owner: LockHolder.Owner, client: ClientKind, submittedAt: Date, lockNames: [String]) {
        self.owner = owner
        self.client = client
        self.submittedAt = submittedAt
        self.lockNames = lockNames
    }

    /// A CI waiter's turn counts as this much earlier than its submission. Going first always would keep an agent
    /// behind a whole burst of CI runs and past its wait limit.
    static let ciHeadStart: TimeInterval = 15 * 60

    /// The earlier line time goes first, then the smaller id.
    public func isAhead(of other: LockWaiter) -> Bool {
        if lineTime != other.lineTime { return lineTime < other.lineTime }
        return owner.id < other.owner.id
    }

    /// `submittedAt`, minus `ciHeadStart` for CI.
    private var lineTime: Date {
        client == .ci ? submittedAt.addingTimeInterval(-Self.ciHeadStart) : submittedAt
    }

    /// For messages, e.g. "ci job 20261214-093000-a1b2c3" or "agent session 20261214-093000-d4e5f6".
    public var summary: String {
        "\(client.rawValue) \(owner.kind) \(owner.id)"
    }

    /// The form `status` reports, like a lock holder: `job_id` or `session_id`, and the lock names left out.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch owner {
        case .job(let id): try container.encode(id, forKey: .jobID)
        case .session(let id): try container.encode(id, forKey: .sessionID)
        }
        try container.encode(client, forKey: .client)
        try container.encode(submittedAt, forKey: .submittedAt)
    }

    private enum CodingKeys: String, CodingKey {
        case jobID = "job_id"
        case sessionID = "session_id"
        case client
        case submittedAt = "submitted_at"
    }
}

/// Where a waiter stands, for the waiting message.
public struct WaitingPlace: Sendable, Equatable {
    /// 1 for the waiter that is first in line.
    public let position: Int
    public let waiterDirectlyAhead: LockWaiter?
    public let firstCandidateHolder: LockHolder?

    /// For example "Waiting for mac-desktop: 2nd in line, behind ci job 2026…; held by agent job 2026… since 21:27…".
    func waitingMessage(for candidates: [NamedLock]) -> String {
        var details = "\(Self.ordinal(position)) in line"
        if let waiterAhead = waiterDirectlyAhead {
            details += ", behind \(waiterAhead.summary)"
        }
        if let holder = firstCandidateHolder {
            details += "; held by \(holder.summary)"
        }
        return "Waiting for \(NamedLock.label(of: candidates)): \(details)…"
    }

    private static func ordinal(_ number: Int) -> String {
        let suffix =
            switch (number % 100, number % 10) {
            case (11...13, _): "th"
            case (_, 1): "st"
            case (_, 2): "nd"
            case (_, 3): "rd"
            default: "th"
            }
        return "\(number)\(suffix)"
    }
}

extension NamedLock {
    /// For a log, e.g. "Took mac-desktop at 14:02:11 after 12m 30s in line."
    func tookMessage(at moment: Date, waitingSince: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "HH:mm:ss"
        let totalSeconds = Int(moment.timeIntervalSince(waitingSince).rounded())
        let duration = totalSeconds >= 60 ? "\(totalSeconds / 60)m \(totalSeconds % 60)s" : "\(totalSeconds)s"
        return "Took \(name) at \(formatter.string(from: moment)) after \(duration) in line."
    }

    /// The names of `candidates` joined for a message, e.g. "sim-slot-1 or sim-slot-2".
    static func label(of candidates: [NamedLock]) -> String {
        candidates.map(\.name).joined(separator: " or ")
    }
}

/// The jobs and UI sessions waiting for locks, in the order in which they may take them. A waiter is in the
/// line while its status says it waits and its runner or keeper is alive, so a crashed or finished one
/// leaves it by itself.
struct LockLine: Sendable {
    private let jobs: JobStore
    private let sessions: SessionStore
    private let now: @Sendable () -> Date

    init(paths: MacTestPaths, now: @escaping @Sendable () -> Date) {
        jobs = JobStore(paths: paths)
        sessions = SessionStore(paths: paths)
        self.now = now
    }

    /// The live waiters whose candidate locks include one of `lockNames`, first in line first.
    func readWaiters(for lockNames: [String]) throws -> [LockWaiter] {
        let waiters = try readJobWaiters(for: lockNames) + readSessionWaiters(for: lockNames)
        return waiters.sorted { $0.isAhead(of: $1) }
    }

    private func readJobWaiters(for lockNames: [String]) throws -> [LockWaiter] {
        var waiters: [LockWaiter] = []
        for id in try jobs.listJobIDs() {
            do {
                let status = try jobs.readStatus(id, now: now())
                guard status.state == .waitingForLock, let waitedNames = status.waitingFor,
                    Self.isWaiting(for: lockNames, waitedNames)
                else { continue }
                let request = try jobs.readRequest(id)
                waiters.append(
                    LockWaiter(
                        owner: .job(id: id.rawValue), client: request.client, submittedAt: request.submittedAt,
                        lockNames: waitedNames))
            } catch JobStoreError.notFound {
                continue  // A job being created has its directory before its files.
            }
        }
        return waiters
    }

    private func readSessionWaiters(for lockNames: [String]) throws -> [LockWaiter] {
        var waiters: [LockWaiter] = []
        for id in try sessions.listSessionIDs() {
            do {
                let status = try sessions.readStatus(id, now: now())
                guard status.state == .waiting, let waitedNames = status.waitingFor,
                    Self.isWaiting(for: lockNames, waitedNames)
                else { continue }
                let request = try sessions.readRequest(id)
                waiters.append(
                    LockWaiter(
                        owner: .session(id: id.rawValue), client: request.client, submittedAt: request.submittedAt,
                        lockNames: waitedNames))
            } catch SessionStoreError.notFound {
                continue  // A session being created has its directory before its files.
            } catch is DecodingError {
                continue  // Written by a newer mac-run, such as before a rollback; it must not stop the line.
            }
        }
        return waiters
    }

    private static func isWaiting(for lockNames: [String], _ waitedNames: [String]) -> Bool {
        !Set(waitedNames).isDisjoint(with: lockNames)
    }

    /// Like `LockAcquisition.acquireFirst`, but `waiter` tries a lock only on its turn: when nobody is ahead of it,
    /// or when fewer waiters are ahead than candidates are free (the second in line may take the second free sim slot).
    func acquire(
        _ candidates: [NamedLock],
        as waiter: LockWaiter,
        holder: LockHolder,
        deadline: Date,
        pollInterval: TimeInterval,
        onWaiting: (WaitingPlace) throws -> Void
    ) throws -> HeldLock {
        let candidateNames = candidates.map(\.name)
        var waitersAhead: [LockWaiter] = []

        func isTurn() throws -> Bool {
            waitersAhead = try readWaiters(for: candidateNames).filter { $0.isAhead(of: waiter) }
            let rank = waitersAhead.count
            if rank == 0 { return true }
            if rank >= candidates.count { return false }
            let freeCandidateCount = candidates.filter { !LockAcquisition.isHeld($0) }.count
            return rank < freeCandidateCount
        }

        return try LockAcquisition.acquireFirst(
            of: candidates,
            holder: holder,
            deadline: deadline,
            pollInterval: pollInterval,
            isTurn: isTurn,
            onWaiting: { _, firstCandidateHolder in
                try onWaiting(
                    WaitingPlace(
                        position: waitersAhead.count + 1,
                        waiterDirectlyAhead: waitersAhead.last,
                        firstCandidateHolder: firstCandidateHolder))
            }
        )
    }
}
