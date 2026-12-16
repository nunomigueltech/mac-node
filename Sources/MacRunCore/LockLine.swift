import Foundation

/// A job that waits for one of `lockNames`. Its place in the line follows `isAhead(of:)`.
public struct LockWaiter: Sendable, Equatable, Encodable {
    public let jobID: JobID
    public let client: ClientKind
    public let submittedAt: Date
    public let lockNames: [String]

    public init(jobID: JobID, client: ClientKind, submittedAt: Date, lockNames: [String]) {
        self.jobID = jobID
        self.client = client
        self.submittedAt = submittedAt
        self.lockNames = lockNames
    }

    /// CI jobs go before agent jobs; within a client the earlier submission goes first, then the smaller job id.
    public func isAhead(of other: LockWaiter) -> Bool {
        if client != other.client { return client == .ci }
        if submittedAt != other.submittedAt { return submittedAt < other.submittedAt }
        return jobID < other.jobID
    }

    /// The form `status` reports: the lock names are left out.
    private enum CodingKeys: String, CodingKey {
        case jobID = "job_id"
        case client
        case submittedAt = "submitted_at"
    }
}

/// Where a waiter stands, for the waiting message.
public struct WaitingPlace: Sendable, Equatable {
    /// 1 for the waiter that is first in line.
    public let position: Int
    public let waiterDirectlyAhead: LockWaiter?
    public let firstCandidate: NamedLock
    public let firstCandidateHolder: LockHolder?
}

/// The jobs waiting for locks, in the order in which they may take them. A job is in the line while its
/// status is `waiting_for_lock` and its runner is alive, so a crashed or finished waiter leaves it by itself.
public struct LockLine: Sendable {
    private let store: JobStore
    private let now: @Sendable () -> Date

    public init(store: JobStore, now: @escaping @Sendable () -> Date) {
        self.store = store
        self.now = now
    }

    /// The live waiters whose candidate locks include one of `lockNames`, first in line first.
    public func readWaiters(for lockNames: [String]) throws -> [LockWaiter] {
        var waiters: [LockWaiter] = []
        for id in try store.listJobIDs() {
            do {
                let status = try store.readStatus(id, now: now())
                guard status.state == .waitingForLock, let waitedNames = status.waitingFor else { continue }
                guard !Set(waitedNames).isDisjoint(with: lockNames) else { continue }
                let request = try store.readRequest(id)
                waiters.append(
                    LockWaiter(jobID: id, client: request.client, submittedAt: request.submittedAt, lockNames: waitedNames))
            } catch JobStoreError.notFound {
                continue  // A job being created has its directory before its files.
            }
        }
        return waiters.sorted { $0.isAhead(of: $1) }
    }

    /// Like `LockAcquisition.acquireFirst`, but `waiter` tries a lock only on its turn: when nobody is ahead of it,
    /// or when fewer waiters are ahead than candidates are free (the second in line may take the second free sim slot).
    public func acquire(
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
            onWaiting: { firstCandidate, firstCandidateHolder in
                try onWaiting(
                    WaitingPlace(
                        position: waitersAhead.count + 1,
                        waiterDirectlyAhead: waitersAhead.last,
                        firstCandidate: firstCandidate,
                        firstCandidateHolder: firstCandidateHolder))
            }
        )
    }
}
