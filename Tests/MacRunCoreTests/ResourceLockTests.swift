import Foundation
import Testing

@testable import MacRunCore

func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "mac-run-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func makeLockTable(in root: URL) -> LockTable {
    LockTable(paths: MacTestPaths(root: root))
}

private let sampleHolder = LockHolder(
    jobID: "job-1",
    client: .agent,
    since: Date(timeIntervalSince1970: 1_700_000_000)
)

private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.05)
    }
    return condition()
}

@Suite struct ResourceLockTests {
    @Test func secondAcquireFailsWhileHeldAndSucceedsAfterRelease() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let buildLock = makeLockTable(in: root).lock(for: .build)

        let first = try #require(try LockAcquisition.tryAcquire(buildLock, holder: sampleHolder))
        #expect(try LockAcquisition.tryAcquire(buildLock, holder: sampleHolder) == nil)

        first.release()
        first.release()
        // Polls briefly: a test running in parallel may be forking a child process, which shares
        // the descriptor until its exec closes it (O_CLOEXEC).
        _ = try LockAcquisition.acquireFirst(
            of: [buildLock], holder: sampleHolder, deadline: Date() + 2, pollInterval: 0.05, onWaiting: { _, _ in })
    }

    @Test func currentHolderReturnsTheHolderWrittenOnAcquire() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let buildLock = makeLockTable(in: root).lock(for: .build)

        let held = try #require(try LockAcquisition.tryAcquire(buildLock, holder: sampleHolder))

        #expect(LockAcquisition.currentHolder(of: buildLock) == sampleHolder)
        held.release()
    }

    @Test func holderIsEncodedWithSnakeCaseKeys() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let buildLock = makeLockTable(in: root).lock(for: .build)

        let held = try #require(try LockAcquisition.tryAcquire(buildLock, holder: sampleHolder))
        let json = try String(contentsOf: buildLock.fileURL, encoding: .utf8)

        #expect(json.contains("\"job_id\""))
        #expect(json.contains("2023-11-14T22:13:20Z"))
        held.release()
    }

    @Test func currentHolderIsNilAndLeavesLockFreeWhenNobodyHoldsIt() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let buildLock = makeLockTable(in: root).lock(for: .build)

        #expect(LockAcquisition.currentHolder(of: buildLock) == nil)
        #expect(!LockAcquisition.isHeld(buildLock))
        #expect(try LockAcquisition.tryAcquire(buildLock, holder: sampleHolder) != nil)
    }

    @Test func acquireFirstReturnsTheFreeSecondSlotWhenFirstIsHeld() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let table = makeLockTable(in: root)
        let slotLocks = Resource.simSlots.map(table.lock(for:))
        let firstSlot = try #require(try LockAcquisition.tryAcquire(slotLocks[0], holder: sampleHolder))

        let acquired = try LockAcquisition.acquireFirst(
            of: slotLocks,
            holder: sampleHolder,
            deadline: Date().addingTimeInterval(5),
            onWaiting: { _, _ in }
        )

        #expect(acquired.lock == slotLocks[1])
        firstSlot.release()
    }

    @Test func acquireFirstTimesOutWithHolderAndReportsWaiting() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let buildLock = makeLockTable(in: root).lock(for: .build)
        let held = try #require(try LockAcquisition.tryAcquire(buildLock, holder: sampleHolder))
        var waitingCallCount = 0

        #expect(throws: LockError.timedOut(lockName: "build", holder: sampleHolder)) {
            try LockAcquisition.acquireFirst(
                of: [buildLock],
                holder: sampleHolder,
                deadline: Date().addingTimeInterval(1.5),
                pollInterval: 0.2,
                onWaiting: { _, _ in waitingCallCount += 1 }
            )
        }

        #expect(waitingCallCount >= 1)
        held.release()
    }

    @Test func lockHeldByChildProcessIsReleasedWhenChildIsKilled() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let buildLock = makeLockTable(in: root).lock(for: .build)
        try FileManager.default.createDirectory(
            at: buildLock.fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let child = Process()
        child.executableURL = URL(filePath: "/usr/bin/lockf")
        child.arguments = ["-k", buildLock.fileURL.path, "/bin/sleep", "30"]
        try child.run()

        let childHoldsLock = waitUntil(timeout: 5) { LockAcquisition.isHeld(buildLock) }
        #expect(childHoldsLock)
        kill(child.processIdentifier, SIGKILL)
        child.waitUntilExit()

        let lockWasReleased = waitUntil(timeout: 5) { !LockAcquisition.isHeld(buildLock) }
        #expect(lockWasReleased)
    }
}
