import Foundation
import LiveCopyCore

/// The process of one test.
protocol HiddenTestProcess: AnyObject {
    /// How the process ended, or nil while it runs.
    func findExit() -> String?
    func kill()
}

/// The copy slots for UI tests, one lock each, as one job takes them: the test slots, then the shared ones.
final class CopySlots {
    let locks: LockTable
    let holder: LockHolder
    private let now: @Sendable () -> Date
    private let readMemoryPressure: () -> MemoryPressure?
    /// Held while this job has a test to run and no slot, which asks the jobs with several to give one up.
    private var wantedLock: HeldLock?

    init(
        locks: LockTable, holder: LockHolder, now: @escaping @Sendable () -> Date,
        readMemoryPressure: @escaping () -> MemoryPressure? = MemoryPressure.readFromKernel
    ) {
        self.locks = locks
        self.holder = holder
        self.now = now
        self.readMemoryPressure = readMemoryPressure
    }

    /// A free slot, or nil when none may be taken now. A job that already runs a test leaves every free slot to a job
    /// that has none, and takes another only while memory pressure is normal.
    func take(isRunningNone: Bool) throws -> (resource: Resource, lock: HeldLock)? {
        if !isRunningNone && (isWantedByAJobWithNone || readMemoryPressure() != .normal) { return nil }
        if let slot = try tryTakeFreeSlot() {
            wantedLock = nil
            return slot
        }
        if isRunningNone && wantedLock == nil {
            wantedLock = try LockAcquisition.tryAcquire(locks.copySlotWanted, holder: nil)
        }
        return nil
    }

    /// Calls `body` with each slot of a UI test copy that is free, holding it meanwhile, until `isInterrupted`.
    /// The shared slots are left alone while a live session waits for one.
    func holdEachFreeSlot(isInterrupted: () -> Bool, _ body: (Resource) -> Void) throws {
        // A job that gave up waiting still asks for a slot, and has no test left for one.
        wantedLock = nil
        for slot in CopyUse.uiTest.slots {
            guard !isInterrupted() else { return }
            if try Resource.sharedSlots.contains(slot) && isLiveSessionWaiting() { continue }
            guard let lock = try LockAcquisition.tryAcquire(locks.lock(for: slot), holder: holder) else { continue }
            defer { lock.release() }
            body(slot)
        }
    }

    private func tryTakeFreeSlot() throws -> (resource: Resource, lock: HeldLock)? {
        if let slot = try tryTakeFirst(of: Resource.uiCopySlots) { return slot }
        // The line is read only when a shared slot is free, as it reads every job and session record.
        let isAnySharedSlotFree = Resource.sharedSlots.contains { !LockAcquisition.isHeld(locks.lock(for: $0)) }
        guard isAnySharedSlotFree, try !isLiveSessionWaiting() else { return nil }
        return try tryTakeFirst(of: Resource.sharedSlots)
    }

    private func tryTakeFirst(of slots: [Resource]) throws -> (resource: Resource, lock: HeldLock)? {
        for slot in slots {
            if let lock = try LockAcquisition.tryAcquire(locks.lock(for: slot), holder: holder) {
                return (slot, lock)
            }
        }
        return nil
    }

    /// Only live sessions wait in a line for the shared slots, and they go first.
    private func isLiveSessionWaiting() throws -> Bool {
        let sharedSlotNames = Resource.sharedSlots.map(\.rawValue)
        return try !LockLine(paths: locks.paths, now: now).readWaiters(for: sharedSlotNames).isEmpty
    }

    /// Whether a job that has tests to run and no slot asks for one.
    var isWantedByAJobWithNone: Bool { LockAcquisition.isHeld(locks.copySlotWanted) }

    /// The error of a job that waited its whole limit for a slot.
    func makeTimeOutError() -> LockError {
        let candidates = CopyUse.uiTest.slots.map { locks.lock(for: $0) }
        return .timedOut(
            lockName: NamedLock.label(of: candidates), holder: LockAcquisition.currentHolder(of: candidates[0]))
    }
}

/// Runs each test in a process of its own, as many at once as there are free copy slots. A slot is one lock, taken
/// for one test, so that jobs share the slots by demand and none waits in a line for them.
struct HiddenUIScheduler {
    static let pollSeconds: TimeInterval = 0.2
    let slots: CopySlots
    /// How long one test's process may live.
    let timeLimitSeconds: TimeInterval
    /// How long the job may have nothing running because every slot is taken.
    let slotWaitSeconds: TimeInterval
    let now: () -> Date
    let sleep: (TimeInterval) -> Void
    let throwIfInterrupted: () throws -> Void
    /// Starts the test on the slot's copy.
    let start: (HiddenTest, Resource) throws -> any HiddenTestProcess
    /// Reads what the ended process left. `exit` is nil when the process was stopped for passing the time limit.
    let collect: (HiddenTest, Resource, _ exit: String?) -> HiddenTestResult
    /// Stops the copies of the app that tests left running.
    let stopCopies: () -> Void
    let onProgress: (_ results: [HiddenTestResult], _ runningCount: Int) throws -> Void

    private struct Run {
        let test: HiddenTest
        let slot: Resource
        let lock: HeldLock
        let process: any HiddenTestProcess
        let startedAt: Date
    }

    /// Returns one result for each test. A thrown error leaves no process or copy running.
    func run(_ tests: [HiddenTest]) throws -> [HiddenTestResult] {
        var waiting = tests[...]
        var running: [Run] = []
        var results: [HiddenTestResult] = []
        var idleSince = now()
        // After an error the copies go before their slots are free: another job may start the same copy at once.
        defer {
            if !running.isEmpty {
                running.forEach { $0.process.kill() }
                stopCopies()
                running.forEach { $0.lock.release() }
            }
        }

        while !waiting.isEmpty || !running.isEmpty {
            try throwIfInterrupted()
            let wasRunning = !running.isEmpty
            for run in running {
                let exit = run.process.findExit()
                guard exit != nil || now().timeIntervalSince(run.startedAt) >= timeLimitSeconds else { continue }
                // A process that was stopped from outside has no result: ask again why, before its result is taken.
                try throwIfInterrupted()
                if exit == nil { run.process.kill() }
                let result = collect(run.test, run.slot, exit)
                run.lock.release()
                running.removeAll { $0.slot == run.slot }
                results.append(result)
                if result.report.wasCopyVisible {
                    throw CommandLineError.internalFailure(
                        "A hidden copy was visible or frontmost in \(run.test.identifier); no further test was started")
                }
                try onProgress(results, running.count)
            }

            // A job that gave up its last slot lets one poll pass when another job asks for a slot, which would else
            // lose every freed slot to a job that looks first.
            let isYielding = wasRunning && running.isEmpty && slots.isWantedByAJobWithNone
            while !isYielding, let test = waiting.first, let slot = try slots.take(isRunningNone: running.isEmpty) {
                waiting = waiting.dropFirst()
                let process = try start(test, slot.resource)
                running.append(Run(test: test, slot: slot.resource, lock: slot.lock, process: process, startedAt: now()))
                try onProgress(results, running.count)
            }

            if running.isEmpty && !waiting.isEmpty {
                if now().timeIntervalSince(idleSince) >= slotWaitSeconds {
                    throw slots.makeTimeOutError()
                }
            } else {
                idleSince = now()
            }
            if !waiting.isEmpty || !running.isEmpty { sleep(Self.pollSeconds) }
        }
        return results
    }
}
