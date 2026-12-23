import Foundation
import Testing

@testable import MacRunCore

/// Holds every temporary folder of this test process.
private let testProcessDirectory = FileManager.default.temporaryDirectory
    .appending(path: "mac-run-tests-\(UUID().uuidString)", directoryHint: .isDirectory)

/// Removes it when the process exits, so no test leaves a folder behind, whether or not it removes its own.
private let removesTestProcessDirectoryAtExit: Void = {
    atexit { try? FileManager.default.removeItem(at: testProcessDirectory) }
}()

func makeTemporaryDirectory() throws -> URL {
    _ = removesTestProcessDirectoryAtExit
    let directory = testProcessDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

/// The stage root and the home folder are inside the temporary root, so no test touches the real home folder.
func makeTestPaths(root: URL) -> MacTestPaths {
    MacTestPaths(
        root: root, stageRoot: root.appending(path: "stage", directoryHint: .isDirectory),
        userTemporaryDirectory: root.appending(path: "user-temp", directoryHint: .isDirectory),
        homeDirectory: root.appending(path: "home", directoryHint: .isDirectory))
}

private func makeLockTable(in root: URL) -> LockTable {
    LockTable(paths: makeTestPaths(root: root))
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

    @Test func acquireFirstNeverTriesTheLocksWhileItIsNotItsTurn() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let freeLock = makeLockTable(in: root).lock(for: .build)

        // A free lock would be taken at once if it were tried, so the timeout shows it was not.
        #expect(throws: LockError.timedOut(lockName: "build", holder: nil)) {
            try LockAcquisition.acquireFirst(
                of: [freeLock], holder: sampleHolder, deadline: Date().addingTimeInterval(0.5),
                pollInterval: 0.05, isTurn: { false }, onWaiting: { _, _ in })
        }
        #expect(!LockAcquisition.isHeld(freeLock))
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

struct LockHolderCodingTests {
    private let since = Date(timeIntervalSince1970: 1_700_000_000)

    private func json(_ holder: LockHolder) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try #require(JSONSerialization.jsonObject(with: encoder.encode(holder)) as? [String: Any])
    }

    private func decode(_ text: String) throws -> LockHolder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(LockHolder.self, from: Data(text.utf8))
    }

    @Test func aJobHolderKeepsItsJSONShape() throws {
        let object = try json(LockHolder(jobID: "job-1", client: .ci, since: since))

        #expect(object["job_id"] as? String == "job-1")
        #expect(object["client"] as? String == "ci")
        #expect(object["since"] as? String == "2023-11-14T22:13:20Z")
        #expect(object["session_id"] == nil)
        #expect(object.count == 3)
    }

    @Test func aSessionHolderHasASessionIdAndNoJobId() throws {
        let object = try json(LockHolder(sessionID: "s-1", client: .agent, since: since))

        #expect(object["session_id"] as? String == "s-1")
        #expect(object["job_id"] == nil)
        #expect(object.count == 3)
    }

    @Test func decodesBothKindsOfHolder() throws {
        let job = try decode(#"{"job_id":"j","client":"ci","since":"2023-11-14T22:13:20Z"}"#)
        let session = try decode(#"{"session_id":"s","client":"agent","since":"2023-11-14T22:13:20Z"}"#)

        #expect(job == LockHolder(jobID: "j", client: .ci, since: since))
        #expect(session == LockHolder(sessionID: "s", client: .agent, since: since))
    }

    @Test func refusesAHolderWithoutAnOwner() {
        #expect(throws: DecodingError.self) {
            try decode(#"{"client":"ci","since":"2023-11-14T22:13:20Z"}"#)
        }
    }

    @Test func summaryNamesTheKindOfOwner() {
        #expect(LockHolder(jobID: "j1", client: .ci, since: since).summary.hasPrefix("ci job j1 since "))
        #expect(LockHolder(sessionID: "s1", client: .agent, since: since).summary.hasPrefix("agent session s1 since "))
    }

    @Test func aSessionHolderSurvivesTheLockFile() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let lock = LockTable(paths: makeTestPaths(root: root)).lock(for: .macDesktop)
        let holder = LockHolder(sessionID: "s1", client: .ci, since: since)
        let held = try #require(try LockAcquisition.tryAcquire(lock, holder: holder))
        defer { held.release() }

        #expect(LockAcquisition.currentHolder(of: lock) == holder)
    }
}
