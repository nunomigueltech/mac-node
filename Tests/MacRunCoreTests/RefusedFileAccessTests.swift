import Foundation
import Testing

@testable import MacRunCore

private let file = URL(filePath: "/Volumes/Build/mac-test/jobs/1/status.json")

/// Opens `file` with an `open` that throws `error` the first `failureCount` times.
private func open(failing failureCount: Int, with error: any Error) -> (result: Result<Int, any Error>, attempts: Int, pauses: [TimeInterval], reports: [String]) {
    var attempts = 0
    var pauses: [TimeInterval] = []
    var reports: [String] = []
    let result = Result {
        try RefusedFileAccess.retrying(file, pause: { pauses.append($0) }, report: { reports.append($0) }) {
            attempts += 1
            if attempts <= failureCount { throw error }
            return attempts
        }
    }
    return (result, attempts, pauses, reports)
}

private func posixError(_ code: Int32) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code))
}

@Suite struct RefusedFileAccessTests {
    @Test(arguments: [EPERM, EACCES])
    func triesAgainAfterARefusalAndReportsIt(code: Int32) throws {
        let outcome = open(failing: 2, with: posixError(code))

        #expect(try outcome.result.get() == 3)
        #expect(outcome.pauses == [0.1, 0.4])
        #expect(outcome.reports == [
            "macOS refused to open /Volumes/Build/mac-test/jobs/1/status.json (errno \(code)); attempt 3 opened it"
        ])
    }

    @Test func recognisesTheRefusalInsideAFoundationError() throws {
        let error = NSError(
            domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError,
            userInfo: [NSUnderlyingErrorKey: posixError(EPERM)])

        #expect(try open(failing: 1, with: error).result.get() == 2)
    }

    @Test func givesUpOnALastingRefusalAndNamesTheFileAndCode() {
        let outcome = open(failing: .max, with: posixError(EPERM))

        #expect(outcome.attempts == 5)
        #expect(throws: RefusedFileAccess.LastingRefusal.self) { try outcome.result.get() }
        #expect(
            outcome.result.failureDescription
                == "macOS refused to open /Volumes/Build/mac-test/jobs/1/status.json 5 times: errno 1, "
                + "Operation not permitted")
    }

    @Test func throwsAnyOtherErrorAtOnce() {
        let outcome = open(failing: .max, with: posixError(ENOENT))

        #expect(outcome.attempts == 1)
        #expect(outcome.pauses.isEmpty)
    }

    @Test func readsAFileThatIsNotThereAsNil() throws {
        let missing = try makeTemporaryDirectory().appending(path: "result.json")

        #expect(try ContractJSON.readIfPresent(JobResult.self, from: missing) == nil)
    }

    @Test func failsForAFileThatStaysUnreadable() throws {
        let unreadable = try makeTemporaryDirectory().appending(path: "result.json")
        try Data("{}".utf8).write(to: unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)

        #expect(throws: RefusedFileAccess.LastingRefusal.self) {
            try ContractJSON.readIfPresent(JobResult.self, from: unreadable)
        }
    }
}

extension Result {
    fileprivate var failureDescription: String? {
        if case .failure(let error) = self { return describeForUser(error) }
        return nil
    }
}

private func refuseEveryOpen(of file: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
}

private func makeUnreadableLock() throws -> NamedLock {
    let lock = NamedLock(name: "test", fileURL: try makeTemporaryDirectory().appending(path: "test.lock"))
    try Data().write(to: lock.fileURL)
    try refuseEveryOpen(of: lock.fileURL)
    return lock
}

@Suite struct RefusedLockAndLogTests {
    @Test func anUnreadableLockCountsAsHeld() throws {
        let lock = try makeUnreadableLock()

        #expect(LockAcquisition.isHeld(lock))
        #expect(LockAcquisition.isHeldWithoutCreatingFile(lock))
    }

    @Test func reportsTheLockThatCountsAsHeld() throws {
        let lock = try makeUnreadableLock()
        var reports: [String] = []

        _ = LockAcquisition.isHeld(lock) { reports.append($0) }
        _ = LockAcquisition.isHeldWithoutCreatingFile(lock) { reports.append($0) }

        #expect(reports.count == 2 && reports.allSatisfy { $0.contains(lock.fileURL.path) })
    }

    @Test func takingAnUnreadableLockFails() throws {
        let lock = try makeUnreadableLock()

        #expect(throws: RefusedFileAccess.LastingRefusal.self) { try LockAcquisition.tryAcquire(lock, holder: nil) }
    }

    @Test func aMissingLockIsNotHeld() throws {
        let file = try makeTemporaryDirectory().appending(path: "missing.lock")

        #expect(!LockAcquisition.isHeldWithoutCreatingFile(NamedLock(name: "test", fileURL: file)))
    }

    @Test func readingAnUnreadableLogNamesTheRefusal() throws {
        let store = JobStore(paths: makeTestPaths(root: try makeTemporaryDirectory()))
        let id = JobID.generate(now: Date())
        let log = store.files(for: id).log
        try FileManager.default.createDirectory(at: store.files(for: id).directory, withIntermediateDirectories: true)
        try Data("line\n".utf8).write(to: log)
        try refuseEveryOpen(of: log)

        #expect(throws: RefusedFileAccess.LastingRefusal.self) {
            try store.readLog(id, fromOffset: 0, maxBytes: 100)
        }
    }

    @Test func stoppingAJobWithAnUnreadableRunnerLockSignalsNothing() throws {
        let store = JobStore(paths: makeTestPaths(root: try makeTemporaryDirectory()))
        let id = JobID.generate(now: Date())
        let files = store.files(for: id)
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        // No process has this id, so a stop that did signal would return false instead of throwing.
        try Data("999999".utf8).write(to: files.runnerPID)
        try Data().write(to: files.runnerLock)
        try refuseEveryOpen(of: files.runnerLock)

        #expect(throws: RefusedFileAccess.LastingRefusal.self) { try JobLauncher(store: store).stop(id) }
    }

    @Test func stoppingAJobWhoseProcessIDStaysUnreadableFails() throws {
        let store = JobStore(paths: makeTestPaths(root: try makeTemporaryDirectory()))
        let id = JobID.generate(now: Date())
        let files = store.files(for: id)
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        try Data("999999".utf8).write(to: files.runnerPID)
        try refuseEveryOpen(of: files.runnerPID)

        #expect(throws: RefusedFileAccess.LastingRefusal.self) { try JobLauncher(store: store).stop(id) }
    }

    @Test func stoppingASessionWhoseProcessIDStaysUnreadableFails() throws {
        let store = SessionStore(paths: makeTestPaths(root: try makeTemporaryDirectory()))
        let id = SessionID.generate(now: Date())
        let files = store.files(for: id)
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        try Data("999999".utf8).write(to: files.keeperPID)
        try refuseEveryOpen(of: files.keeperPID)

        #expect(throws: RefusedFileAccess.LastingRefusal.self) { try SessionLauncher(store: store).stop(id) }
    }

    @Test func aRunningSessionWithAnUnreadableRequestStillCountsAsLive() throws {
        let store = SessionStore(paths: makeTestPaths(root: try makeTemporaryDirectory()))
        let request = SessionRequest(
            target: .live, appJobID: "20261214-093000-a1b2c3", device: nil, driver: nil, client: .agent,
            submittedAt: sessionTestStart)
        let id = try store.create(request, app: sessionTestApp, now: sessionTestStart)
        let keeperLock = try LockAcquisition.tryAcquire(store.sessionLock(for: id), holder: nil)
        try refuseEveryOpen(of: store.files(for: id).request)

        #expect(store.listRunningLiveSessionDirectories() == [store.files(for: id).internalDirectory])
        keeperLock?.release()
    }
}
