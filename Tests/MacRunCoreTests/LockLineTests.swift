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
) -> LockWaiter {
    LockWaiter(owner: .job(id: rawJobID), client: client, submittedAt: submittedAt, lockNames: ["build"])
}

private struct LineFixture {
    let environment: SessionTestEnvironment
    let line: LockLine

    var locks: LockTable { environment.locks }

    init() throws {
        environment = try SessionTestEnvironment()
        line = LockLine(paths: environment.paths, now: { submittedAt + 60 })
    }

    func remove() {
        try? FileManager.default.removeItem(at: environment.root)
    }

    func addWaitingJob(
        _ rawJobID: String, client: ClientKind = .agent, submittedAt: Date = submittedAt, waitingFor: [String]
    ) throws -> HeldLock {
        try environment.addWaitingJob(rawJobID, client: client, submittedAt: submittedAt, waitingFor: waitingFor)
    }

    func addWaitingSession(
        _ rawSessionID: String, client: ClientKind = .agent, submittedAt: Date = submittedAt, waitingFor: [String]
    ) throws -> HeldLock {
        try environment.addWaitingSession(
            rawSessionID, client: client, submittedAt: submittedAt, waitingFor: waitingFor)
    }

    func finishJob(_ rawJobID: String) throws {
        try environment.finishJob(rawJobID)
    }

    func readWaiterIDs(for lockNames: [String]) throws -> [String] {
        try line.readWaiters(for: lockNames).map(\.owner.id)
    }

    /// Tries to take the locks as `waiter` with a short budget; nil when the budget ran out.
    func tryAcquiring(_ candidates: [NamedLock], as waiter: LockWaiter) throws -> HeldLock? {
        do {
            return try line.acquire(
                candidates, as: waiter, holder: LockHolder(jobID: waiter.owner.id, client: waiter.client, since: submittedAt),
                deadline: Date().addingTimeInterval(0.4), pollInterval: 0.05, onWaiting: { _ in })
        } catch LockError.timedOut {
            return nil
        }
    }
}

@Suite struct LockLineOrderTests {
    @Test func theEarlierSubmissionGoesFirst() throws {
        let earlier = makeWaiter(submittedAt: submittedAt)
        let later = makeWaiter("20231114-221320-000000", submittedAt: submittedAt + 1)

        #expect(earlier.isAhead(of: later))
        #expect(!later.isAhead(of: earlier))
    }

    @Test func aCiJobSubmittedTenMinutesAfterAnAgentJobGoesBeforeIt() throws {
        let agent = makeWaiter(client: .agent, submittedAt: submittedAt)
        let ci = makeWaiter(client: .ci, submittedAt: submittedAt + 10 * 60)

        #expect(ci.isAhead(of: agent))
        #expect(!agent.isAhead(of: ci))
    }

    @Test func aCiJobSubmittedTwentyMinutesAfterAnAgentJobGoesBehindIt() throws {
        let agent = makeWaiter(client: .agent, submittedAt: submittedAt)
        let ci = makeWaiter(client: .ci, submittedAt: submittedAt + 20 * 60)

        #expect(agent.isAhead(of: ci))
        #expect(!ci.isAhead(of: agent))
    }

    @Test func aCiJobSubmittedExactlyFifteenMinutesAfterAnAgentJobFallsBackToTheJobID() throws {
        let agent = makeWaiter("20231114-221320-bbbbbb", client: .agent, submittedAt: submittedAt)
        let ci = makeWaiter("20231114-221320-aaaaaa", client: .ci, submittedAt: submittedAt + 15 * 60)

        #expect(ci.isAhead(of: agent))
        #expect(!agent.isAhead(of: ci))
    }

    @Test func theJobIDBreaksATieInSubmissionTime() throws {
        let smallerID = makeWaiter("20231114-221320-aaaaaa")
        let largerID = makeWaiter("20231114-221320-bbbbbb")

        #expect(smallerID.isAhead(of: largerID))
        #expect(!largerID.isAhead(of: smallerID))
    }

    @Test func aWaiterIsNotAheadOfItself() throws {
        let waiter = makeWaiter()

        #expect(!waiter.isAhead(of: waiter))
    }
}

@Suite struct LockTookMessageTests {
    private let lock = NamedLock(name: "mac-desktop", fileURL: URL(fileURLWithPath: "/tmp/mac-desktop.lock"))

    @Test func theMessageNamesTheLockAndTheTimeInLineInMinutesAndSeconds() {
        let message = lock.tookMessage(at: submittedAt, waitingSince: submittedAt - (12 * 60 + 30))

        #expect(message.hasPrefix("Took mac-desktop at "))
        #expect(message.hasSuffix(" after 12m 30s in line."))
    }

    @Test func theMessageLeavesOutMinutesBelowOneMinute() {
        #expect(lock.tookMessage(at: submittedAt, waitingSince: submittedAt).hasSuffix(" after 0s in line."))
        #expect(lock.tookMessage(at: submittedAt, waitingSince: submittedAt - 59).hasSuffix(" after 59s in line."))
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

        try fixture.environment.jobs.writeStatus(JobStatus(state: .building, message: "Building", updatedAt: submittedAt), for: id)

        #expect(try fixture.readWaiterIDs(for: ["build"]).isEmpty)
    }
}

@Suite struct LockLineSessionTests {
    @Test func aSessionIsOrderedWithJobsByClientThenTime() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let earlierJob = try fixture.addWaitingJob("20231114-221320-aaaaaa", submittedAt: submittedAt, waitingFor: ["mac-desktop"])
        let session = try fixture.addWaitingSession("20231114-221320-bbbbbb", submittedAt: submittedAt + 5, waitingFor: ["mac-desktop"])
        let laterCiJob = try fixture.addWaitingJob(
            "20231114-221320-cccccc", client: .ci, submittedAt: submittedAt + 9, waitingFor: ["mac-desktop"])
        defer { [earlierJob, session, laterCiJob].forEach { $0.release() } }

        let waiters = try fixture.line.readWaiters(for: ["mac-desktop"])

        #expect(
            waiters.map(\.owner)
                == [
                    .job(id: "20231114-221320-cccccc"), .job(id: "20231114-221320-aaaaaa"),
                    .session(id: "20231114-221320-bbbbbb"),
                ])
    }

    @Test func readWaitersLeavesOutASessionWhoseKeeperIsGone() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let crashedKeeper = try fixture.addWaitingSession("20231114-221320-aaaaaa", waitingFor: ["mac-desktop"])

        crashedKeeper.release()

        #expect(try fixture.readWaiterIDs(for: ["mac-desktop"]).isEmpty)
    }

    @Test func readWaitersLeavesOutASessionThatIsNotWaiting() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let keeper = try fixture.addWaitingSession("20231114-221320-aaaaaa", waitingFor: ["mac-desktop"])
        defer { keeper.release() }
        let id = try #require(SessionID(validating: "20231114-221320-aaaaaa"))
        var status = try fixture.environment.store.readStoredStatus(id)

        status.state = .starting
        status.waitingFor = nil
        try fixture.environment.store.writeStatus(status, for: id)

        #expect(try fixture.readWaiterIDs(for: ["mac-desktop"]).isEmpty)
    }

    @Test func aJobWaitsBehindALiveSessionAhead() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let desktop = fixture.locks.lock(for: .macDesktop)
        let keeperAhead = try fixture.addWaitingSession("20231114-221320-aaaaaa", waitingFor: ["mac-desktop"])
        defer { keeperAhead.release() }
        let jobBehind = makeWaiter("20231114-221320-bbbbbb", submittedAt: submittedAt + 1)

        #expect(try fixture.tryAcquiring([desktop], as: jobBehind) == nil)
    }

    @Test func waitersAreEncodedWithAJobIDOrASessionID() throws {
        let jobWaiter = makeWaiter("20231114-221320-aaaaaa")
        let sessionWaiter = LockWaiter(
            owner: .session(id: "20231114-221320-bbbbbb"), client: .ci, submittedAt: submittedAt, lockNames: ["mac-desktop"])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        let jobJSON = try #require(JSONSerialization.jsonObject(with: encoder.encode(jobWaiter)) as? [String: Any])
        let sessionJSON = try #require(JSONSerialization.jsonObject(with: encoder.encode(sessionWaiter)) as? [String: Any])

        #expect(jobJSON["job_id"] as? String == "20231114-221320-aaaaaa")
        #expect(jobJSON["session_id"] == nil)
        #expect(sessionJSON["session_id"] as? String == "20231114-221320-bbbbbb")
        #expect(sessionJSON["job_id"] == nil)
        #expect(sessionJSON["client"] as? String == "ci")
        #expect(sessionJSON["submitted_at"] as? String == "2023-11-14T22:13:20Z")
        #expect(sessionJSON["lock_names"] == nil)
    }

    @Test func aWaiterNamesItsKindInTheSummary() throws {
        let sessionWaiter = LockWaiter(
            owner: .session(id: "20231114-221320-bbbbbb"), client: .agent, submittedAt: submittedAt, lockNames: [])

        #expect(sessionWaiter.summary == "agent session 20231114-221320-bbbbbb")
        #expect(makeWaiter("20231114-221320-aaaaaa", client: .ci).summary == "ci job 20231114-221320-aaaaaa")
    }
}

@Suite struct LockLineAcquireTests {
    @Test func aWaiterBehindALiveOneDoesNotTakeAFreeLock() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let build = fixture.locks.lock(for: .build)
        let runnerAhead = try fixture.addWaitingJob("20231114-221320-aaaaaa", waitingFor: ["build"])
        defer { runnerAhead.release() }
        let waiterBehind = makeWaiter("20231114-221320-bbbbbb", submittedAt: submittedAt + 1)

        #expect(try fixture.tryAcquiring([build], as: waiterBehind) == nil)
        #expect(!LockAcquisition.isHeld(build))
    }

    @Test func aWaiterTakesTheLockOnceTheOneAheadFinished() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let build = fixture.locks.lock(for: .build)
        let runnerAhead = try fixture.addWaitingJob("20231114-221320-aaaaaa", waitingFor: ["build"])
        defer { runnerAhead.release() }
        let waiterBehind = makeWaiter("20231114-221320-bbbbbb", submittedAt: submittedAt + 1)

        try fixture.finishJob("20231114-221320-aaaaaa")

        #expect(try fixture.tryAcquiring([build], as: waiterBehind) != nil)
    }

    @Test func aWaiterTakesTheLockOnceTheRunnerAheadIsGone() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let build = fixture.locks.lock(for: .build)
        let runnerAhead = try fixture.addWaitingJob("20231114-221320-aaaaaa", waitingFor: ["build"])
        let waiterBehind = makeWaiter("20231114-221320-bbbbbb", submittedAt: submittedAt + 1)

        runnerAhead.release()

        #expect(try fixture.tryAcquiring([build], as: waiterBehind) != nil)
    }

    @Test func aCiWaiterTakesAFreeLockAheadOfAnEarlierAgentWaiter() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let build = fixture.locks.lock(for: .build)
        let agentRunner = try fixture.addWaitingJob("20231114-221320-aaaaaa", waitingFor: ["build"])
        defer { agentRunner.release() }
        let ciWaiter = makeWaiter("20231114-221320-bbbbbb", client: .ci, submittedAt: submittedAt + 50)

        #expect(try fixture.tryAcquiring([build], as: ciWaiter) != nil)
    }

    @Test func theSecondInLineTakesAFreeSlotWhenBothSlotsAreFree() throws {
        let fixture = try LineFixture()
        defer { fixture.remove() }
        let slots = Resource.simSlots.map { fixture.locks.lock(for: $0) }
        let runnerAhead = try fixture.addWaitingJob("20231114-221320-aaaaaa", waitingFor: slots.map(\.name))
        defer { runnerAhead.release() }
        let secondInLine = makeWaiter("20231114-221320-bbbbbb", submittedAt: submittedAt + 1)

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
        let secondInLine = makeWaiter("20231114-221320-bbbbbb", submittedAt: submittedAt + 1)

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
        let thirdInLine = makeWaiter("20231114-221320-cccccc", submittedAt: submittedAt + 2)
        var reportedPlace: WaitingPlace?

        _ = try? fixture.line.acquire(
            [build], as: thirdInLine, holder: LockHolder(jobID: thirdInLine.owner.id, client: .agent, since: submittedAt),
            deadline: Date().addingTimeInterval(0.2), pollInterval: 0.05, onWaiting: { reportedPlace = $0 })

        #expect(reportedPlace?.position == 3)
        #expect(reportedPlace?.waiterDirectlyAhead?.owner.id == "20231114-221320-bbbbbb")
    }
}
