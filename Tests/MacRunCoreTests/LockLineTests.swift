import Foundation
import Testing

@testable import MacRunCore

private let submittedAt = Date(timeIntervalSince1970: 1_700_000_000)
private let someJobID = "20231114-221320-aaaaaa"

private func makeJobID(_ rawValue: String) throws -> JobID {
    try #require(JobID(validating: rawValue))
}

private func makeWaiter(
    _ rawJobID: String = someJobID, client: ClientKind = .agent, submittedAt: Date = submittedAt
) throws -> LockWaiter {
    LockWaiter(jobID: try makeJobID(rawJobID), client: client, submittedAt: submittedAt, lockNames: ["build"])
}

private struct LineFixture {
    let root: URL
    let store: JobStore
    let locks: LockTable
    let line: LockLine

    init() throws {
        root = try makeTemporaryDirectory()
        let paths = makeTestPaths(root: root)
        store = JobStore(paths: paths)
        locks = LockTable(paths: paths)
        line = LockLine(store: store, now: { submittedAt + 60 })
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    /// A job as the runner leaves it while it waits; the returned lock is its live runner.
    func addWaitingJob(
        _ rawJobID: String, client: ClientKind = .agent, submittedAt: Date = submittedAt, waitingFor: [String]
    ) throws -> HeldLock {
        let id = try makeJobID(rawJobID)
        let request = JobRequest(
            workspaceID: "0123456789abcdef", action: .test, platform: .macos, kind: .unit, subdir: nil,
            workspaceFile: nil, project: nil, scheme: nil, device: nil, only: [], includePerformance: false,
            client: client, lockWaitSeconds: 600, submittedAt: submittedAt)
        try FileManager.default.createDirectory(at: store.files(for: id).directory, withIntermediateDirectories: true)
        try ContractJSON.write(request, to: store.files(for: id).request)
        try store.writeStatus(
            JobStatus(state: .waitingForLock, message: "Waiting", updatedAt: submittedAt, waitingFor: waitingFor), for: id)
        return try #require(try LockAcquisition.tryAcquire(store.runnerLock(for: id), holder: nil))
    }

    func finishJob(_ rawJobID: String) throws {
        try store.writeStatus(
            JobStatus(
                state: .finished, message: "Done", updatedAt: submittedAt, outcome: .passed, exitCode: 0),
            for: try makeJobID(rawJobID))
    }

    func readWaiterIDs(for lockNames: [String]) throws -> [String] {
        try line.readWaiters(for: lockNames).map(\.jobID.rawValue)
    }

    /// Tries to take the locks as `waiter` with a short budget; nil when the budget ran out.
    func tryAcquiring(_ candidates: [NamedLock], as waiter: LockWaiter) throws -> HeldLock? {
        do {
            return try line.acquire(
                candidates, as: waiter, holder: LockHolder(jobID: waiter.jobID.rawValue, client: waiter.client, since: submittedAt),
                deadline: Date().addingTimeInterval(0.4), pollInterval: 0.05, onWaiting: { _ in })
        } catch LockError.timedOut {
            return nil
        }
    }
}

@Suite struct LockLineOrderTests {
    @Test func theEarlierSubmissionGoesFirst() throws {
        let earlier = try makeWaiter(submittedAt: submittedAt)
        let later = try makeWaiter("20231114-221320-000000", submittedAt: submittedAt + 1)

        #expect(earlier.isAhead(of: later))
        #expect(!later.isAhead(of: earlier))
    }

    @Test func aCiJobGoesBeforeAnEarlierAgentJob() throws {
        let earlierAgent = try makeWaiter(client: .agent, submittedAt: submittedAt)
        let laterCi = try makeWaiter(client: .ci, submittedAt: submittedAt + 100)

        #expect(laterCi.isAhead(of: earlierAgent))
        #expect(!earlierAgent.isAhead(of: laterCi))
    }

    @Test func theJobIDBreaksATieInSubmissionTime() throws {
        let smallerID = try makeWaiter("20231114-221320-aaaaaa")
        let largerID = try makeWaiter("20231114-221320-bbbbbb")

        #expect(smallerID.isAhead(of: largerID))
        #expect(!largerID.isAhead(of: smallerID))
    }

    @Test func aWaiterIsNotAheadOfItself() throws {
        let waiter = try makeWaiter()

        #expect(!waiter.isAhead(of: waiter))
    }
}

@Suite struct LockLineReadingTests {
    @Test func readWaitersListsTheLiveWaitersInLineOrder() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let laterAgent = try fixture.addWaitingJob("20231114-221320-aaaaaa", submittedAt: submittedAt + 5, waitingFor: ["build"])
        let ci = try fixture.addWaitingJob("20231114-221320-bbbbbb", client: .ci, submittedAt: submittedAt + 9, waitingFor: ["build"])
        let earlierAgent = try fixture.addWaitingJob("20231114-221320-cccccc", submittedAt: submittedAt, waitingFor: ["build"])
        defer { [laterAgent, ci, earlierAgent].forEach { $0.release() } }

        #expect(
            try fixture.readWaiterIDs(for: ["build"])
                == ["20231114-221320-bbbbbb", "20231114-221320-cccccc", "20231114-221320-aaaaaa"])
    }

    @Test func readWaitersLeavesOutAJobWhoseRunnerIsGone() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let crashedRunner = try fixture.addWaitingJob("20231114-221320-aaaaaa", waitingFor: ["build"])
        let liveRunner = try fixture.addWaitingJob("20231114-221320-bbbbbb", waitingFor: ["build"])
        defer { liveRunner.release() }

        crashedRunner.release()

        #expect(try fixture.readWaiterIDs(for: ["build"]) == ["20231114-221320-bbbbbb"])
    }

    @Test func readWaitersLeavesOutAJobInATerminalState() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let runner = try fixture.addWaitingJob("20231114-221320-aaaaaa", waitingFor: ["build"])
        defer { runner.release() }

        try fixture.finishJob("20231114-221320-aaaaaa")

        #expect(try fixture.readWaiterIDs(for: ["build"]).isEmpty)
    }

    @Test func readWaitersLeavesOutJobsWaitingForOtherLocks() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let deskWaiter = try fixture.addWaitingJob("20231114-221320-aaaaaa", waitingFor: ["mac-desktop"])
        let slotWaiter = try fixture.addWaitingJob("20231114-221320-bbbbbb", waitingFor: ["sim-slot-1", "sim-slot-2"])
        defer { [deskWaiter, slotWaiter].forEach { $0.release() } }

        #expect(try fixture.readWaiterIDs(for: ["build"]).isEmpty)
        #expect(try fixture.readWaiterIDs(for: ["mac-desktop"]) == ["20231114-221320-aaaaaa"])
        #expect(try fixture.readWaiterIDs(for: ["sim-slot-2"]) == ["20231114-221320-bbbbbb"])
    }

    @Test func readWaitersLeavesOutAJobThatIsNotWaiting() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let runner = try fixture.addWaitingJob("20231114-221320-aaaaaa", waitingFor: ["build"])
        defer { runner.release() }
        let id = try makeJobID("20231114-221320-aaaaaa")

        try fixture.store.writeStatus(JobStatus(state: .building, message: "Building", updatedAt: submittedAt), for: id)

        #expect(try fixture.readWaiterIDs(for: ["build"]).isEmpty)
    }
}

@Suite struct LockLineAcquireTests {
    @Test func aWaiterBehindALiveOneDoesNotTakeAFreeLock() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let build = fixture.locks.lock(for: .build)
        let runnerAhead = try fixture.addWaitingJob("20231114-221320-aaaaaa", waitingFor: ["build"])
        defer { runnerAhead.release() }
        let waiterBehind = try makeWaiter("20231114-221320-bbbbbb", submittedAt: submittedAt + 1)

        #expect(try fixture.tryAcquiring([build], as: waiterBehind) == nil)
        #expect(!LockAcquisition.isHeld(build))
    }

    @Test func aWaiterTakesTheLockOnceTheOneAheadFinished() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let build = fixture.locks.lock(for: .build)
        let runnerAhead = try fixture.addWaitingJob("20231114-221320-aaaaaa", waitingFor: ["build"])
        defer { runnerAhead.release() }
        let waiterBehind = try makeWaiter("20231114-221320-bbbbbb", submittedAt: submittedAt + 1)

        try fixture.finishJob("20231114-221320-aaaaaa")

        #expect(try fixture.tryAcquiring([build], as: waiterBehind) != nil)
    }

    @Test func aWaiterTakesTheLockOnceTheRunnerAheadIsGone() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let build = fixture.locks.lock(for: .build)
        let runnerAhead = try fixture.addWaitingJob("20231114-221320-aaaaaa", waitingFor: ["build"])
        let waiterBehind = try makeWaiter("20231114-221320-bbbbbb", submittedAt: submittedAt + 1)

        runnerAhead.release()

        #expect(try fixture.tryAcquiring([build], as: waiterBehind) != nil)
    }

    @Test func aCiWaiterTakesAFreeLockAheadOfAnEarlierAgentWaiter() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let build = fixture.locks.lock(for: .build)
        let agentRunner = try fixture.addWaitingJob("20231114-221320-aaaaaa", waitingFor: ["build"])
        defer { agentRunner.release() }
        let ciWaiter = try makeWaiter("20231114-221320-bbbbbb", client: .ci, submittedAt: submittedAt + 50)

        #expect(try fixture.tryAcquiring([build], as: ciWaiter) != nil)
    }

    @Test func theSecondInLineTakesAFreeSlotWhenBothSlotsAreFree() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let slots = Resource.simSlots.map { fixture.locks.lock(for: $0) }
        let runnerAhead = try fixture.addWaitingJob("20231114-221320-aaaaaa", waitingFor: slots.map(\.name))
        defer { runnerAhead.release() }
        let secondInLine = try makeWaiter("20231114-221320-bbbbbb", submittedAt: submittedAt + 1)

        let held = try #require(try fixture.tryAcquiring(slots, as: secondInLine))

        #expect(held.lock == slots[0])
    }

    @Test func theSecondInLineWaitsWhenOnlyOneSlotIsFree() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let slots = Resource.simSlots.map { fixture.locks.lock(for: $0) }
        let runnerAhead = try fixture.addWaitingJob("20231114-221320-aaaaaa", waitingFor: slots.map(\.name))
        defer { runnerAhead.release() }
        let busySlot = try #require(try LockAcquisition.tryAcquire(slots[0], holder: nil))
        defer { busySlot.release() }
        let secondInLine = try makeWaiter("20231114-221320-bbbbbb", submittedAt: submittedAt + 1)

        #expect(try fixture.tryAcquiring(slots, as: secondInLine) == nil)
        #expect(!LockAcquisition.isHeld(slots[1]))
    }

    @Test func onWaitingReportsThePlaceBehindTheWaiterDirectlyAhead() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let build = fixture.locks.lock(for: .build)
        let firstRunner = try fixture.addWaitingJob("20231114-221320-aaaaaa", waitingFor: ["build"])
        let secondRunner = try fixture.addWaitingJob("20231114-221320-bbbbbb", submittedAt: submittedAt + 1, waitingFor: ["build"])
        defer { [firstRunner, secondRunner].forEach { $0.release() } }
        let thirdInLine = try makeWaiter("20231114-221320-cccccc", submittedAt: submittedAt + 2)
        var reportedPlace: WaitingPlace?

        _ = try? fixture.line.acquire(
            [build], as: thirdInLine, holder: LockHolder(jobID: thirdInLine.jobID.rawValue, client: .agent, since: submittedAt),
            deadline: Date().addingTimeInterval(0.2), pollInterval: 0.05, onWaiting: { reportedPlace = $0 })

        #expect(reportedPlace?.position == 3)
        #expect(reportedPlace?.waiterDirectlyAhead?.jobID.rawValue == "20231114-221320-bbbbbb")
        #expect(reportedPlace?.firstCandidate == build)
    }
}
