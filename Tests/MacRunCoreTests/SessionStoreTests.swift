import Foundation
import Testing

@testable import MacRunCore

struct SessionIDTests {
    @Test func acceptsTheJobIdSyntax() {
        #expect(SessionID(validating: "20261214-093000-a1b2c3")?.rawValue == "20261214-093000-a1b2c3")
    }

    @Test(arguments: ["", "nope", "20261214-093000-A1B2C3", "20261214-093000-a1b2c", "../20261214-093000-a1b2c3", "2026121-093000-a1b2c3"])
    func rejectsAnythingElse(text: String) {
        #expect(SessionID(validating: text) == nil)
    }

    @Test func generatesValidIdsFromTheTime() throws {
        let id = SessionID.generate(now: Date(timeIntervalSince1970: 1_700_000_000))

        #expect(id.rawValue.hasPrefix("20231114-221320-"))
        #expect(SessionID(validating: id.rawValue) == id)
    }

    @Test func decodingRejectsAnInvalidId() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(SessionID.self, from: Data("\"nope\"".utf8))
        }
    }
}

struct SessionStoreTests {
    private func makeStore() throws -> (store: SessionStore, root: URL) {
        let root = try makeTemporaryDirectory()
        return (SessionStore(paths: makeTestPaths(root: root)), root)
    }

    @Test func readsNoSystemLookFromAMissingOrDamagedFile() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = store.files(for: try createSession(store))
        #expect(files.readSystemAppearance() == nil)

        try Data("sepia".utf8).write(to: files.systemAppearance)

        #expect(files.readSystemAppearance() == nil)
    }

    private func createSession(_ store: SessionStore, at now: Date = sessionTestStart) throws -> SessionID {
        let request = SessionRequest(
            target: .mac, appJobID: "20261214-093000-a1b2c3", device: nil, driver: .macui, client: .agent, submittedAt: now)
        return try store.create(request, app: sessionTestApp, now: now)
    }

    @Test func createsAStartingSessionWithItsFiles() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let id = try createSession(store)

        let status = try store.readStoredStatus(id)
        #expect(status.state == .starting)
        #expect(status.target == .mac)
        #expect(status.app == sessionTestApp)
        #expect(status.startedAt == sessionTestStart)
        #expect(try store.readRequest(id).appJobID == "20261214-093000-a1b2c3")
        #expect(FileManager.default.fileExists(atPath: store.files(for: id).log.path))
    }

    @Test func writesSnakeCaseKeysInSortedOrder() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try createSession(store)
        var status = try store.readStoredStatus(id)
        status.endReason = .timeLimit
        status.app.pid = 77
        status.homeGeneration = 1
        try store.writeStatus(status, for: id)

        let json = try String(contentsOf: store.files(for: id).state, encoding: .utf8)

        let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(object["end_reason"] as? String == "time_limit")
        #expect(object["home_generation"] as? Int == 1)
        #expect(object["updated_at"] as? String == "2023-11-14T22:13:20Z")
        let app = try #require(object["app"] as? [String: Any])
        #expect(app["bundle_id"] as? String == "dev.macnode.fixture")
        #expect(app["executable_name"] as? String == "Fixture")
        #expect(app["pid"] as? Int == 77)
        #expect(object["ends_at"] == nil)
        let keyOrder = json.components(separatedBy: "\n").compactMap { $0.hasPrefix("  \"") ? $0.split(separator: "\"")[1] : nil }
        #expect(keyOrder == keyOrder.sorted())
    }

    @Test func readingAMissingSessionThrowsNotFound() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try #require(SessionID(validating: "20261214-093000-a1b2c3"))

        #expect(throws: SessionStoreError.self) { try store.readStoredStatus(id) }
    }

    // MARK: Keeper liveness

    @Test func aLiveKeepersStatusIsReportedAsStored() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try createSession(store)
        let lock = try #require(try LockAcquisition.tryAcquire(store.sessionLock(for: id), holder: nil))
        defer { lock.release() }

        let status = try store.readStatus(id, now: sessionTestStart.addingTimeInterval(3600))

        #expect(status.state == .starting)
    }

    @Test func aFreshStartingSessionGetsThirtySecondsForItsKeeper() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try createSession(store)

        #expect(try store.readStatus(id, now: sessionTestStart.addingTimeInterval(29)).state == .starting)
        let late = try store.readStatus(id, now: sessionTestStart.addingTimeInterval(30))
        #expect(late.state == .ended)
        #expect(late.endReason == .keeperDied)
    }

    @Test func anActiveSessionWithoutKeeperIsEndedAtOnce() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try createSession(store)
        var active = try store.readStoredStatus(id)
        active.state = .active
        try store.writeStatus(active, for: id)

        let status = try store.readStatus(id, now: sessionTestStart.addingTimeInterval(1))

        #expect(status.state == .ended)
        #expect(status.endReason == .keeperDied)
        #expect(status.message == "Session keeper exited without finishing")
        #expect(status.app == active.app)
        #expect(try store.readStoredStatus(id).state == .active)  // readers never write
    }

    @Test func anEndedSessionKeepsItsReason() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try createSession(store)
        var ended = try store.readStoredStatus(id)
        ended.state = .ended
        ended.endReason = .idle
        try store.writeStatus(ended, for: id)

        #expect(try store.readStatus(id, now: sessionTestStart.addingTimeInterval(9999)) == ended)
    }

    // MARK: Activity, end requests, listing

    @Test func activityIsTheModificationTimeOfTheActivityFile() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try createSession(store)
        #expect(store.readLastActivity(of: id) == nil)

        try store.touchActivity(id, now: sessionTestStart.addingTimeInterval(42))

        #expect(store.readLastActivity(of: id) == sessionTestStart.addingTimeInterval(42))
        try store.touchActivity(id, now: sessionTestStart.addingTimeInterval(50))
        #expect(store.readLastActivity(of: id) == sessionTestStart.addingTimeInterval(50))
    }

    @Test func remembersAnEndRequest() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try createSession(store)
        #expect(!store.isEndRequested(id))

        try store.requestEnd(id)

        #expect(store.isEndRequested(id))
    }

    @Test func listsSessionsOldestFirstAndIgnoresOtherEntries() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let newer = try createSession(store, at: sessionTestStart.addingTimeInterval(100))
        let older = try createSession(store, at: sessionTestStart)
        let sessionsDirectory = makeTestPaths(root: root).sessionsDirectory
        try FileManager.default.createDirectory(
            at: sessionsDirectory.appending(path: "not-a-session"), withIntermediateDirectories: true)

        #expect(try store.listSessionIDs() == [older, newer])
    }

    @Test func listsNothingBeforeAnySessionExists() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(try store.listSessionIDs().isEmpty)
    }

    @Test func homeDirectoriesAreNumberedFromOne() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try createSession(store)

        #expect(store.files(for: id).homeDirectory(generation: 1).lastPathComponent == "home-1")
        #expect(store.files(for: id).homeDirectory(generation: 3).lastPathComponent == "home-3")
    }

    @Test func keepsRecordsOnTheBuildVolumeAndWhatMacUITouchesOnTheInternalDisk() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try createSession(store)
        let files = store.files(for: id)
        let internalDirectory = files.internalDirectory

        #expect(internalDirectory.path == makeTestPaths(root: root).stageRoot.path + "/sessions/\(id)")
        for movedFile in [files.appOutputLog, files.screenshotPNG, files.typedText, files.homeDirectory(generation: 2)] {
            #expect(movedFile.deletingLastPathComponent().path == internalDirectory.path)
        }
        #expect(files.appCopy(named: "Fixture.app").path == internalDirectory.path + "/app/Fixture.app")
        for recordFile in [files.request, files.state, files.log, files.activity, files.logsCursor, files.pushPayload, files.keeperPID] {
            #expect(recordFile.deletingLastPathComponent().path == files.directory.path)
        }
    }

    @Test func deletesTheInternalFolderAndNothingElse() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try createSession(store)
        let otherID = try createSession(store)
        for sessionID in [id, otherID] {
            try FileManager.default.createDirectory(
                at: store.files(for: sessionID).homeDirectory(generation: 1), withIntermediateDirectories: true)
        }

        try store.deleteInternalFiles(of: id)

        #expect(!FileManager.default.fileExists(atPath: store.files(for: id).internalDirectory.path))
        #expect(FileManager.default.fileExists(atPath: store.files(for: otherID).internalDirectory.path))
        #expect(FileManager.default.fileExists(atPath: store.files(for: id).state.path))
    }

    @Test func deletingWithoutAnInternalFolderOrStageRootDoesNothing() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try createSession(store)

        try store.deleteInternalFiles(of: id)
        try FileManager.default.createDirectory(at: makeTestPaths(root: root).stageRoot, withIntermediateDirectories: true)
        try store.deleteInternalFiles(of: id)
    }
}

struct SessionLimitsTests {
    private func decide(
        idleSeconds: TimeInterval = 0, ageSeconds: TimeInterval = 0, isEndRequested: Bool = false,
        isTerminationRequested: Bool = false
    ) -> SessionLimits.Decision {
        let now = sessionTestStart.addingTimeInterval(ageSeconds)
        return SessionLimits.decide(
            now: now, startedAt: sessionTestStart, lastActivityAt: now.addingTimeInterval(-idleSeconds),
            isEndRequested: isEndRequested, isTerminationRequested: isTerminationRequested)
    }

    @Test func keepsRunningWhileRecentlyActive() {
        #expect(decide(idleSeconds: 5, ageSeconds: 30) == .keepRunning)
    }

    @Test func endsAsIdleAtExactlyOneHundredTwentySeconds() {
        #expect(decide(idleSeconds: 119, ageSeconds: 300) == .keepRunning)
        #expect(decide(idleSeconds: 120, ageSeconds: 300) == .end(.idle))
    }

    @Test func endsAtTheTimeLimitAtExactlyTwelveHundredSeconds() {
        #expect(decide(ageSeconds: 1199) == .keepRunning)
        #expect(decide(ageSeconds: 1200) == .end(.timeLimit))
    }

    @Test func theTimeLimitWinsOverIdleness() {
        #expect(decide(idleSeconds: 500, ageSeconds: 1300) == .end(.timeLimit))
    }

    @Test func endsAsEndedByClientWhenEndWasRequested() {
        #expect(decide(isEndRequested: true) == .end(.endedByClient))
    }

    @Test func endsAsEndedByClientOnSIGTERM() {
        #expect(decide(isTerminationRequested: true) == .end(.endedByClient))
    }

    @Test func aRequestToEndWinsOverTheLimits() {
        #expect(decide(idleSeconds: 500, ageSeconds: 5000, isEndRequested: true) == .end(.endedByClient))
    }

    private func decideWhileWaiting(
        secondsSinceRequest: TimeInterval = 0, secondsSincePoll: TimeInterval = 0, isEndRequested: Bool = false,
        isTerminationRequested: Bool = false
    ) -> SessionLimits.Decision {
        let now = sessionTestStart.addingTimeInterval(secondsSinceRequest)
        return SessionLimits.decideWhileWaiting(
            now: now, submittedAt: sessionTestStart, lastPollAt: now.addingTimeInterval(-secondsSincePoll),
            isEndRequested: isEndRequested, isTerminationRequested: isTerminationRequested)
    }

    @Test func aWaitingSessionKeepsItsPlaceWhilePolled() {
        #expect(decideWhileWaiting(secondsSinceRequest: 600, secondsSincePoll: 30) == .keepRunning)
    }

    @Test func aWaitingSessionGivesUpAtExactlyOneHundredTwentySecondsWithoutAPoll() {
        #expect(decideWhileWaiting(secondsSinceRequest: 300, secondsSincePoll: 119) == .keepRunning)
        #expect(decideWhileWaiting(secondsSinceRequest: 300, secondsSincePoll: 120) == .giveUp(.nobodyPolled))
    }

    @Test func aWaitingSessionGivesUpAtExactlyThirtySixHundredSecondsEvenWhenPolled() {
        #expect(decideWhileWaiting(secondsSinceRequest: 3599) == .keepRunning)
        #expect(decideWhileWaiting(secondsSinceRequest: 3600) == .giveUp(.waitedTooLong))
    }

    @Test func aWaitingSessionEndsAsEndedByClientWhenEndWasRequestedOrOnSIGTERM() {
        #expect(decideWhileWaiting(isEndRequested: true) == .end(.endedByClient))
        #expect(decideWhileWaiting(isTerminationRequested: true) == .end(.endedByClient))
    }

    @Test func aRequestToEndWinsOverTheWaitingLimits() {
        #expect(
            decideWhileWaiting(secondsSinceRequest: 5000, secondsSincePoll: 500, isEndRequested: true)
                == .end(.endedByClient))
    }

    @Test func theWaitingLimitsAreTheIdleLimitAndTheJobsDefaultLockWait() {
        #expect(SessionLimits.unpolledWaitSeconds == SessionLimits.idleSeconds)
        #expect(SessionLimits.lockWaitSeconds == TimeInterval(CommandParser.defaultLockWaitSeconds))
    }
}
