import Foundation
import LiveCopyCore
import Testing

@testable import MacRunCore

private final class FakeTestProcess: HiddenTestProcess {
    var looksUntilExit: Int
    private(set) var isKilled = false

    init(looksUntilExit: Int) {
        self.looksUntilExit = looksUntilExit
    }

    func findExit() -> String? {
        looksUntilExit -= 1
        return looksUntilExit < 0 ? "exit 0" : nil
    }

    func kill() { isKilled = true }
}

/// A scheduler on locks in a temporary folder, with a clock that each pause moves on.
private final class SchedulerFixture {
    let environment: SessionTestEnvironment
    var locks: LockTable { environment.locks }
    var processes: [FakeTestProcess] = []
    var startedSlots: [Resource] = []
    var mostAtOnce = 0
    var looksUntilExit = 2
    var visibleTest: String?
    var memoryPressure = MemoryPressure.normal
    var interruptAfterStarts = Int.max
    /// Interrupts once a process has ended, as a guard that stopped it does.
    var interruptsOnceAProcessEnded = false
    var collectedCount = 0
    var areSlotsHeldAsCopiesStop: [Bool] = []
    var startTimes: [Date] = []
    var endTimes: [Date] = []
    private var time = Date(timeIntervalSince1970: 0)

    init() throws {
        environment = try SessionTestEnvironment()
    }

    var slots: CopySlots {
        CopySlots(
            locks: locks, holder: LockHolder(jobID: "job", client: .agent, since: time),
            now: { sessionTestStart }, readMemoryPressure: { self.memoryPressure })
    }

    func hold(_ resource: Resource) throws -> HeldLock {
        try #require(try LockAcquisition.tryAcquire(locks.lock(for: resource), holder: nil))
    }

    func run(_ count: Int, timeLimitSeconds: TimeInterval = 60, slotWaitSeconds: TimeInterval = 60) throws -> [HiddenTestResult] {
        let scheduler = HiddenUIScheduler(
            slots: slots, timeLimitSeconds: timeLimitSeconds, slotWaitSeconds: slotWaitSeconds, now: { self.time },
            sleep: { self.time += $0 },
            throwIfInterrupted: {
                let isStoppedFromOutside =
                    self.interruptsOnceAProcessEnded && self.processes.contains { $0.looksUntilExit < 0 }
                if isStoppedFromOutside || self.processes.count >= self.interruptAfterStarts {
                    throw JobInterruption.cancelled
                }
            },
            start: { _, slot in
                let process = FakeTestProcess(looksUntilExit: self.looksUntilExit)
                self.processes.append(process)
                self.startTimes.append(self.time)
                self.startedSlots.append(slot)
                return process
            },
            collect: { test, _, exit in
                self.endTimes.append(self.time)
                self.collectedCount += 1
                var report = HiddenTestReport(outcome: exit == nil ? .failed : .passed)
                report.wasCopyVisible = test.name == self.visibleTest
                return HiddenTestResult(test: test, report: report)
            },
            stopCopies: {
                self.areSlotsHeldAsCopiesStop = self.startedSlots.map { LockAcquisition.isHeld(self.locks.lock(for: $0)) }
            },
            onProgress: { _, running in self.mostAtOnce = max(self.mostAtOnce, running) })
        return try scheduler.run((0..<count).map { HiddenTest(target: "T", name: "C/test\($0)") })
    }
}

struct HiddenUISchedulerTests {
    @Test func runsAsManyTestsAtOnceAsThereAreSlots() throws {
        let fixture = try SchedulerFixture()

        let results = try fixture.run(10)

        #expect(results.count == 10)
        #expect(fixture.mostAtOnce == 8)
    }

    @Test func takesTheTestSlotsBeforeTheSharedOnes() throws {
        let fixture = try SchedulerFixture()

        _ = try fixture.run(5)

        #expect(fixture.startedSlots == Resource.uiCopySlots + [.sharedSlot1])
    }

    @Test func leavesTheSharedSlotsToAWaitingLiveSession() throws {
        let fixture = try SchedulerFixture()
        let keeper = try fixture.environment.addWaitingSession(
            "20231114-221320-aaaaaa", waitingFor: CopyUse.live.slots.map(\.rawValue))
        defer { keeper.release() }

        _ = try fixture.run(10)

        #expect(fixture.mostAtOnce == 4)
        #expect(Set(fixture.startedSlots) == Set(Resource.uiCopySlots))
    }

    @Test(arguments: [MemoryPressure.warning, .critical])
    func runsOneTestAtATimeWhileMemoryPressureIsNotNormal(pressure: MemoryPressure) throws {
        let fixture = try SchedulerFixture()
        fixture.memoryPressure = pressure

        let results = try fixture.run(3)

        #expect(results.count == 3)
        #expect(fixture.mostAtOnce == 1)
    }

    @Test func runsOnTheOnlyFreeSlot() throws {
        let fixture = try SchedulerFixture()
        let others = try CopyUse.uiTest.slots.dropLast().map(fixture.hold)
        defer { others.forEach { $0.release() } }

        _ = try fixture.run(3)

        #expect(fixture.startedSlots == [.sharedSlot4, .sharedSlot4, .sharedSlot4])
    }

    @Test func takesNoSecondSlotWhileAnotherJobHasNone() throws {
        let fixture = try SchedulerFixture()
        let wanted = try #require(try LockAcquisition.tryAcquire(fixture.locks.copySlotWanted, holder: nil))
        defer { wanted.release() }

        _ = try fixture.run(3)

        #expect(fixture.mostAtOnce == 1)
    }

    @Test func letsOnePollPassWithItsLastSlotWhileAnotherJobHasNone() throws {
        let fixture = try SchedulerFixture()
        let wanted = try #require(try LockAcquisition.tryAcquire(fixture.locks.copySlotWanted, holder: nil))
        defer { wanted.release() }

        _ = try fixture.run(2)

        #expect(fixture.startTimes[1] == fixture.endTimes[0] + HiddenUIScheduler.pollSeconds)
    }

    @Test func asksForASlotWhileItHasNone() throws {
        let fixture = try SchedulerFixture()
        let others = try CopyUse.uiTest.slots.map(fixture.hold)
        let slots = fixture.slots

        #expect(try slots.take(isRunningNone: true) == nil)
        #expect(LockAcquisition.isHeld(fixture.locks.copySlotWanted))

        others[0].release()
        let taken = try slots.take(isRunningNone: true)
        #expect(taken?.resource == .uiCopySlot1)
        #expect(!LockAcquisition.isHeld(fixture.locks.copySlotWanted))
        others.forEach { $0.release() }
    }

    @Test func asksForNoSlotWhileItHoldsEachFreeOne() throws {
        let fixture = try SchedulerFixture()
        let others = try CopyUse.uiTest.slots.map(fixture.hold)
        let slots = fixture.slots
        #expect(try slots.take(isRunningNone: true) == nil)
        others[0].release()
        var wasAskingForASlot: [Bool] = []

        try slots.holdEachFreeSlot(isInterrupted: { false }) { _ in
            wasAskingForASlot.append(LockAcquisition.isHeld(fixture.locks.copySlotWanted))
        }

        #expect(wasAskingForASlot == [false])
        others.forEach { $0.release() }
    }

    @Test func givesUpWhenNoSlotComesFreeWithinTheWaitLimit() throws {
        let fixture = try SchedulerFixture()
        let others = try CopyUse.uiTest.slots.map(fixture.hold)
        defer { others.forEach { $0.release() } }

        #expect(throws: LockError.self) { try fixture.run(1, slotWaitSeconds: 1) }
    }

    @Test func stopsATestThatPassesItsTimeLimit() throws {
        let fixture = try SchedulerFixture()
        fixture.looksUntilExit = .max

        let results = try fixture.run(1, timeLimitSeconds: 1)

        #expect(results.map(\.report.outcome) == [.failed])
        #expect(fixture.processes.first?.isKilled == true)
    }

    @Test func leavesNoProcessRunningAfterACancel() throws {
        let fixture = try SchedulerFixture()
        fixture.looksUntilExit = .max
        fixture.interruptAfterStarts = 1

        #expect(throws: JobInterruption.self) { try fixture.run(12) }
        #expect(fixture.processes.count == 8)
        let areAllKilled = fixture.processes.allSatisfy { $0.isKilled }
        #expect(areAllKilled)
        #expect(!LockAcquisition.isHeld(fixture.locks.lock(for: .uiCopySlot1)))
    }

    @Test func stopsTheCopiesBeforeItsSlotsAreFreeAfterACancel() throws {
        let fixture = try SchedulerFixture()
        fixture.looksUntilExit = .max
        fixture.interruptAfterStarts = 2

        #expect(throws: JobInterruption.self) { try fixture.run(2) }
        #expect(fixture.areSlotsHeldAsCopiesStop == [true, true])
        #expect(!LockAcquisition.isHeld(fixture.locks.lock(for: .uiCopySlot1)))
    }

    @Test func takesNoResultFromAProcessThatWasStoppedFromOutside() throws {
        let fixture = try SchedulerFixture()
        fixture.interruptsOnceAProcessEnded = true

        #expect(throws: JobInterruption.self) { try fixture.run(3) }
        #expect(fixture.collectedCount == 0)
    }

    @Test func startsNothingMoreAfterACopyWasVisible() throws {
        let fixture = try SchedulerFixture()
        fixture.visibleTest = "C/test0"

        #expect(throws: CommandLineError.self) { try fixture.run(20) }
        #expect(fixture.processes.count == 8)
    }
}
