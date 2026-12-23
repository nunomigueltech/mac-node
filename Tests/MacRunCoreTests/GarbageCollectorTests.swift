import Foundation
import Testing

@testable import MacRunCore

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let secondsPerDay: TimeInterval = 86_400
private let gigabyte = 1_000_000_000

private func daysAgo(_ days: Double) -> Date {
    now.addingTimeInterval(-days * secondsPerDay)
}

private func makeJobID(_ number: Int) -> JobID {
    JobID(validating: String(format: "20261101-1000%02d-aaaaaa", number))!
}

private final class ObservedValues<Value: Sendable>: @unchecked Sendable {
    private let stateLock = NSLock()
    private var recorded: [Value] = []

    var values: [Value] { stateLock.withLock { recorded } }

    func record(_ value: Value) {
        stateLock.withLock { recorded.append(value) }
    }
}

/// A temporary mac-test root and builder home, filled by the tests.
private struct CollectorFixture {
    let base: URL
    let paths: MacTestPaths
    let home: URL
    let workspaces: WorkspaceStore
    let jobs: JobStore
    let sessions: SessionStore
    let locks: LockTable

    var root: URL { paths.root }

    init() throws {
        base = try makeTemporaryDirectory().resolvingSymlinksInPath()
        paths = makeTestPaths(root: base.appending(path: "mac-test", directoryHint: .isDirectory))
        home = base.appending(path: "home", directoryHint: .isDirectory)
        workspaces = WorkspaceStore(paths: paths)
        jobs = JobStore(paths: paths)
        sessions = SessionStore(paths: paths)
        locks = LockTable(paths: paths)
        try paths.createDirectories()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: base)
    }

    func makeCollector(freeBytes: Int = 500 * gigabyte) -> GarbageCollector {
        GarbageCollector(paths: paths, homeDirectory: home, readFreeBytes: { _ in freeBytes }, now: { now })
    }

    func write(_ text: String, to relativePath: String, under directory: URL? = nil) throws {
        let file = (directory ?? root).appending(path: relativePath)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    func exists(_ relativePath: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: root.appending(path: relativePath).path)) != nil
    }

    func entries(in relativePath: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: relativePath).path)) ?? []
    }

    var logLines: [String] {
        let text = (try? String(contentsOf: paths.gcLogFile, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    var isGCLockHeld: Bool {
        LockAcquisition.isHeld(NamedLock(name: "gc", fileURL: paths.gcLockFile))
    }

    // MARK: Building the tree

    @discardableResult
    func addWorkspace(
        _ sourcePath: String, client: ClientKind = .agent, lastUsedDaysAgo: Double = 1
    ) throws -> WorkspaceID {
        let id = try workspaces.initialize(
            sourcePath: sourcePath, branch: nil, client: client, now: daysAgo(lastUsedDaysAgo))
        try write("source", to: "workspaces/\(id)/src/main.swift")
        try write("object", to: "workspaces/\(id)/DerivedData/Build/main.o")
        return id
    }

    /// A results folder, and with an `outcome` also the job record that tells how the job ended.
    func addResultsFolder(
        of workspace: WorkspaceID, jobNumber: Int, outcome: JobOutcome? = .passed, finishedDaysAgo: Double = 20
    ) throws {
        let jobID = makeJobID(jobNumber)
        try write("{}", to: "workspaces/\(workspace)/results/\(jobID)/summary.json")
        guard let outcome else { return }
        try FileManager.default.createDirectory(at: jobs.files(for: jobID).directory, withIntermediateDirectories: true)
        let finishedAt = daysAgo(finishedDaysAgo)
        try jobs.writeStatus(
            JobStatus(state: .finished, message: "done", updatedAt: finishedAt, outcome: outcome, exitCode: outcome.exitCode),
            for: jobID)
        try jobs.writeResult(
            JobResult(outcome: outcome, exitCode: outcome.exitCode, resultsDirectory: "unused", finishedAt: finishedAt),
            for: jobID)
    }

    func addEndedJobRecord(jobNumber: Int, endedDaysAgo: Double, state: JobState = .finished) throws {
        let jobID = makeJobID(jobNumber)
        try FileManager.default.createDirectory(at: jobs.files(for: jobID).directory, withIntermediateDirectories: true)
        try jobs.writeStatus(JobStatus(state: state, message: "done", updatedAt: daysAgo(endedDaysAgo)), for: jobID)
    }

    @discardableResult
    func addSession(
        appPath: String = "/elsewhere/App.app", state: SessionState, stateChangedDaysAgo: Double
    ) throws -> SessionID {
        let request = SessionRequest(
            target: .mac, appJobID: makeJobID(1).rawValue, device: nil, driver: .macui, client: .agent, submittedAt: now)
        let app = SessionApp(path: appPath, bundleID: "dev.macnode.fixture", executableName: "Fixture")
        let id = try sessions.create(request, app: app, now: daysAgo(stateChangedDaysAgo))
        var status = try sessions.readStoredStatus(id)
        status.state = state
        status.updatedAt = daysAgo(stateChangedDaysAgo)
        try sessions.writeStatus(status, for: id)
        return id
    }

    /// A stage folder with one product file and a `.last-used` marker last modified `lastUsedDaysAgo` days ago.
    func addStage(_ id: WorkspaceID, lastUsedDaysAgo: Double) throws {
        let stage = paths.stageRoot.appending(path: id.rawValue, directoryHint: .isDirectory)
        try write("product", to: "Debug/App", under: stage)
        try write("", to: ".last-used", under: stage)
        try FileManager.default.setAttributes(
            [.modificationDate: daysAgo(lastUsedDaysAgo)], ofItemAtPath: stage.appending(path: ".last-used").path)
    }

    func stageExists(_ id: WorkspaceID) -> Bool {
        FileManager.default.fileExists(atPath: paths.stageRoot.appending(path: id.rawValue).path)
    }

    /// A session's folder on the internal disk with an app copy in it. The session is `state`, or has no
    /// record at all when `state` is nil.
    @discardableResult
    func addSessionStage(state: SessionState?) throws -> SessionID {
        let id = try state.map { try addSession(state: $0, stateChangedDaysAgo: 0) }
            ?? SessionID.generate(now: now)
        try write("app", to: "app/Fixture.app/Contents/MacOS/Fixture", under: sessions.files(for: id).internalDirectory)
        return id
    }

    func sessionStageExists(_ id: SessionID) -> Bool {
        FileManager.default.fileExists(atPath: sessions.files(for: id).internalDirectory.path)
    }

    func hold(_ lock: NamedLock) throws -> HeldLock {
        try #require(try LockAcquisition.tryAcquire(lock, holder: nil))
    }
}

private func deletedPaths(_ report: GarbageCollectionReport) -> [String] {
    report.actions.filter { $0.decision == .delete }.map(\.path)
}

private func skippedPaths(_ report: GarbageCollectionReport) -> [String] {
    report.actions.filter { $0.decision == .skip }.map(\.path)
}

@Suite struct GarbageCollectorStageTests {
    @Test func aDryRunListsAStaleStageAndLeavesIt() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let id = try fixture.addWorkspace("/src/app")
        try fixture.addStage(id, lastUsedDaysAgo: 10)

        let report = try fixture.makeCollector().run(schedule: .regular, isDryRun: true, goneWorkspaces: [])

        let action = try #require(report.actions.first { $0.rule == .staleStage })
        #expect(action.root == .stage)
        #expect(action.path == id.rawValue)
        #expect(action.decision == .delete)
        #expect(fixture.stageExists(id))
    }

    @Test func aRealRunDeletesAStaleStageAndLogsItUnderTheStageRoot() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let id = try fixture.addWorkspace("/src/app")
        let fresh = try fixture.addWorkspace("/src/fresh")
        try fixture.addStage(id, lastUsedDaysAgo: 10)
        try fixture.addStage(fresh, lastUsedDaysAgo: 1)

        let report = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(!fixture.stageExists(id))
        #expect(fixture.stageExists(fresh))
        #expect(deletedPaths(report) == [id.rawValue])
        #expect(fixture.logLines.contains { $0.contains("delete rule=stale-stage path=stage/\(id) ") })
        #expect(
            (try? FileManager.default.contentsOfDirectory(atPath: fixture.paths.stageRoot.appending(path: ".trash").path))?
                .isEmpty ?? true)
    }

    @Test func aRealRunDeletesTheStageOfAFolderlessWorkspace() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let orphan = WorkspaceID.forSourcePath("/src/orphan")
        try fixture.addStage(orphan, lastUsedDaysAgo: 0)

        _ = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(!fixture.stageExists(orphan))
    }

    @Test func aRealRunSkipsAStageWhoseWorkspaceLockIsHeld() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let id = try fixture.addWorkspace("/src/app")
        try fixture.addStage(id, lastUsedDaysAgo: 10)
        let held = try fixture.hold(fixture.locks.workspaceLock(workspaceID: id.rawValue))
        defer { held.release() }

        let report = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(skippedPaths(report) == [id.rawValue])
        #expect(fixture.stageExists(id))
    }

    @Test func aMissingStageRootMeansNoStages() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }

        let report = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(report.actions.isEmpty)
    }
}

@Suite struct GarbageCollectorSessionStageTests {
    @Test func aDryRunListsTheFolderOfAnEndedSessionAndLeavesIt() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let id = try fixture.addSessionStage(state: .ended)

        let report = try fixture.makeCollector().run(schedule: .regular, isDryRun: true, goneWorkspaces: [])

        let action = try #require(report.actions.first { $0.rule == .sessionStageOfEndedSession })
        #expect(action.root == .stage)
        #expect(action.path == "sessions/\(id)")
        #expect(action.decision == .delete)
        #expect(fixture.sessionStageExists(id))
    }

    @Test func aRealRunDeletesTheFoldersOfEndedAndMissingSessionsAndLogsThem() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let ended = try fixture.addSessionStage(state: .ended)
        let missing = try fixture.addSessionStage(state: nil)

        _ = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(!fixture.sessionStageExists(ended))
        #expect(!fixture.sessionStageExists(missing))
        #expect(fixture.logLines.contains { $0.contains("delete rule=session-stage-of-ended-session path=stage/sessions/\(ended) ") })
        #expect(fixture.exists("sessions/\(ended)/state.json"))
    }

    @Test func aRealRunKeepsTheFolderOfASessionThatIsNotEnded() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let active = try fixture.addSessionStage(state: .active)

        let report = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(fixture.sessionStageExists(active))
        #expect(report.actions.isEmpty)
    }

    @Test func aRealRunKeepsTheFolderOfAnEndedSessionWhoseKeeperStillHoldsItsLock() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let id = try fixture.addSessionStage(state: .ended)
        let held = try fixture.hold(fixture.sessions.sessionLock(for: id))
        defer { held.release() }

        _ = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(fixture.sessionStageExists(id))
    }

    @Test func theSessionsFolderIsNeverTakenForAWorkspaceStage() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let active = try fixture.addSessionStage(state: .active)

        let report = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(report.actions.allSatisfy { $0.rule != .staleStage && $0.rule != .stageOfRemovedWorkspace })
        #expect(fixture.sessionStageExists(active))
    }
}

@Suite struct GarbageCollectorDeletionTests {
    @Test func deletesStaleWorkspacesKeepsFreshOnesAndLogsEachAction() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let stale = try fixture.addWorkspace("/src/stale", lastUsedDaysAgo: 8)
        let fresh = try fixture.addWorkspace("/src/fresh", lastUsedDaysAgo: 1)

        let report = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(!fixture.exists("workspaces/\(stale)"))
        #expect(fixture.exists("workspaces/\(fresh)/src/main.swift"))
        #expect(deletedPaths(report) == ["workspaces/\(stale)"])
        #expect(fixture.entries(in: ".trash").isEmpty)
        #expect(fixture.logLines.count == 2)
        #expect(fixture.logLines[0].contains("delete rule=stale-workspace path=workspaces/\(stale)"))
        #expect(fixture.logLines[1].contains("gc finished schedule=regular dry_run=false deleted=1 skipped=0"))
        #expect(fixture.logLines[1].hasPrefix("2027-01-15T08:00:00Z "))
    }

    @Test func emptiesTrashLeftOversBeforeDeleting() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        try fixture.write("old", to: ".trash/leftover/file.txt")

        _ = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(fixture.entries(in: ".trash").isEmpty)
    }

    @Test func deletesAGoneWorkspaceButNotACiOne() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let gone = try fixture.addWorkspace("/src/gone")
        let ci = try fixture.addWorkspace("/src/ci", client: .ci)

        let report = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [gone, ci])

        #expect(!fixture.exists("workspaces/\(gone)"))
        #expect(fixture.exists("workspaces/\(ci)/src/main.swift"))
        #expect(skippedPaths(report) == ["workspaces/\(ci)"])
    }

    @Test func skipsAGoneIDThatIsALinkAndLeavesItsTargetAlone() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let linkedID = WorkspaceID.forSourcePath("/src/linked")
        let outside = fixture.base.appending(path: "outside", directoryHint: .isDirectory)
        try fixture.write("secret", to: "secret.txt", under: outside)
        try FileManager.default.createSymbolicLink(
            atPath: fixture.root.appending(path: "workspaces/\(linkedID)").path, withDestinationPath: outside.path)

        let report = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [linkedID])

        #expect(skippedPaths(report) == ["workspaces/\(linkedID)"])
        #expect(fixture.exists("workspaces/\(linkedID)"))
        #expect(FileManager.default.fileExists(atPath: outside.appending(path: "secret.txt").path))
    }

    @Test func keepsRecentFailuresBeyondTheNewestFiveUsingTheOutcomeOfTheJobRecord() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let workspace = try fixture.addWorkspace("/src/app")
        try fixture.addResultsFolder(of: workspace, jobNumber: 1, outcome: .testsFailed, finishedDaysAgo: 2)
        try fixture.addResultsFolder(of: workspace, jobNumber: 2, outcome: .passed, finishedDaysAgo: 2)
        for number in 3...7 {
            try fixture.addResultsFolder(of: workspace, jobNumber: number, finishedDaysAgo: 1)
        }

        _ = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(fixture.exists("workspaces/\(workspace)/results/\(makeJobID(1))"))
        #expect(!fixture.exists("workspaces/\(workspace)/results/\(makeJobID(2))"))
        #expect(fixture.entries(in: "workspaces/\(workspace)/results").count == 6)
    }

    @Test func deletesEndedRecordsOlderThanFourteenDaysAndKeepsTheRest() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        try fixture.addEndedJobRecord(jobNumber: 1, endedDaysAgo: 15)
        try fixture.addEndedJobRecord(jobNumber: 2, endedDaysAgo: 3)
        try fixture.addEndedJobRecord(jobNumber: 3, endedDaysAgo: 30, state: .building)
        let oldSession = try fixture.addSession(state: .ended, stateChangedDaysAgo: 16)
        let recentSession = try fixture.addSession(state: .ended, stateChangedDaysAgo: 2)
        let unfinishedSession = try fixture.addSession(state: .active, stateChangedDaysAgo: 20)

        _ = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(!fixture.exists("jobs/\(makeJobID(1))"))
        #expect(fixture.exists("jobs/\(makeJobID(2))"))
        #expect(fixture.exists("jobs/\(makeJobID(3))"))
        #expect(!fixture.exists("sessions/\(oldSession)"))
        #expect(fixture.exists("sessions/\(recentSession)"))
        #expect(fixture.exists("sessions/\(unfinishedSession)"))
    }

    @Test func nightlyWipesDerivedDataOfCiWorkspacesOnly() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let ci = try fixture.addWorkspace("/src/ci", client: .ci)
        let agent = try fixture.addWorkspace("/src/agent")

        _ = try fixture.makeCollector().run(schedule: .nightly, isDryRun: false, goneWorkspaces: [])

        #expect(!fixture.exists("workspaces/\(ci)/DerivedData"))
        #expect(fixture.exists("workspaces/\(ci)/src/main.swift"))
        #expect(fixture.exists("workspaces/\(agent)/DerivedData/Build/main.o"))
    }

    @Test func lowDiskWipesDerivedDataButKeepsTheRestOfTheWorkspaces() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let older = try fixture.addWorkspace("/src/older", lastUsedDaysAgo: 5)
        let newer = try fixture.addWorkspace("/src/newer", lastUsedDaysAgo: 1)

        let report = try fixture.makeCollector(freeBytes: 100 * gigabyte).run(
            schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(!fixture.exists("workspaces/\(older)/DerivedData"))
        #expect(!fixture.exists("workspaces/\(newer)/DerivedData"))
        #expect(fixture.exists("workspaces/\(older)/src/main.swift"))
        #expect(deletedPaths(report).first == "workspaces/\(older)/DerivedData")
    }

    @Test func neverTouchesTheCiFolder() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        try fixture.write("keep", to: "ci/checkout/file.txt")
        try fixture.write("keep", to: "ci/marker.txt")
        try fixture.addWorkspace("/src/stale", lastUsedDaysAgo: 30)

        _ = try fixture.makeCollector(freeBytes: 0).run(schedule: .weekly, isDryRun: false, goneWorkspaces: [])

        #expect(fixture.exists("ci/checkout/file.txt"))
        #expect(fixture.exists("ci/marker.txt"))
    }
}

@Suite struct GarbageCollectorLockTests {
    @Test func skipsAWorkspaceWhoseJobLockIsHeld() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let busy = try fixture.addWorkspace("/src/busy", lastUsedDaysAgo: 30)
        let heldLock = try fixture.hold(fixture.locks.workspaceLock(workspaceID: busy.rawValue))
        defer { heldLock.release() }

        let report = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(fixture.exists("workspaces/\(busy)/src/main.swift"))
        #expect(skippedPaths(report) == ["workspaces/\(busy)"])
        #expect(fixture.logLines[0].contains("skip rule=stale-workspace"))
    }

    @Test func skipsAWorkspaceWithALiveSession() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let inUse = try fixture.addWorkspace("/src/in-use", lastUsedDaysAgo: 30)
        let appPath = fixture.paths.workspaceDirectory(id: inUse.rawValue).path + "/DerivedData/Build/Products/Debug/App.app"
        try fixture.addSession(appPath: appPath, state: .starting, stateChangedDaysAgo: 0)

        let report = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(fixture.exists("workspaces/\(inUse)/src/main.swift"))
        #expect(skippedPaths(report) == ["workspaces/\(inUse)"])
    }

    @Test func holdsTheWorkspaceJobLockWhileDeletingFromTheWorkspace() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let stale = try fixture.addWorkspace("/src/stale", lastUsedDaysAgo: 30)
        let workspaceLock = fixture.locks.workspaceLock(workspaceID: stale.rawValue)
        let observedHeld = ObservedValues<Bool>()
        var collector = fixture.makeCollector()
        collector.beforeDeletion = { _ in observedHeld.record(LockAcquisition.isHeld(workspaceLock)) }

        _ = try collector.run(schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(observedHeld.values == [true])
        #expect(!LockAcquisition.isHeld(workspaceLock))
    }

    @Test func holdsTheBuildLockWhileWipingPackages() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        try fixture.write("cache", to: "packages/xcode/a.bin")
        let buildLock = fixture.locks.lock(for: .build)
        let observedHeld = ObservedValues<Bool>()
        var collector = fixture.makeCollector()
        collector.beforeDeletion = { _ in observedHeld.record(LockAcquisition.isHeld(buildLock)) }

        _ = try collector.run(schedule: .weekly, isDryRun: false, goneWorkspaces: [])

        #expect(observedHeld.values == [true, true])
        #expect(!LockAcquisition.isHeld(buildLock))
    }

    @Test func refusesToRunWhileAnotherGcHoldsTheGcLock() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let heldLock = try fixture.hold(NamedLock(name: "gc", fileURL: fixture.paths.gcLockFile))
        defer { heldLock.release() }

        #expect(throws: GarbageCollectionError.self) {
            try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [])
        }
        #expect(fixture.logLines.isEmpty)
    }

    @Test func releasesTheGcLockWhenItIsDone() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }

        _ = try fixture.makeCollector().run(schedule: .regular, isDryRun: false, goneWorkspaces: [])

        #expect(!fixture.isGCLockHeld)
    }
}

@Suite struct GarbageCollectorWeeklyTests {
    @Test func wipesTheContentsOfBothPackageFoldersButKeepsTheFolders() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        try fixture.write("a", to: "packages/xcode/Cache/a.bin")
        try fixture.write("b", to: "packages/xcode/b.bin")
        try fixture.write("c", to: "packages/swiftpm/repos/c.bin")

        let report = try fixture.makeCollector().run(schedule: .weekly, isDryRun: false, goneWorkspaces: [])

        #expect(fixture.entries(in: "packages/xcode").isEmpty)
        #expect(fixture.entries(in: "packages/swiftpm").isEmpty)
        #expect(fixture.exists("packages/xcode"))
        #expect(fixture.exists("packages/swiftpm"))
        #expect(deletedPaths(report) == ["packages/xcode", "packages/swiftpm"])
    }

    @Test func skipsThePackageWipeWhenTheBuildLockIsHeld() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        try fixture.write("a", to: "packages/xcode/a.bin")
        let heldLock = try fixture.hold(fixture.locks.lock(for: .build))
        defer { heldLock.release() }

        let report = try fixture.makeCollector().run(schedule: .weekly, isDryRun: false, goneWorkspaces: [])

        #expect(fixture.exists("packages/xcode/a.bin"))
        #expect(deletedPaths(report).isEmpty)
        #expect(skippedPaths(report) == ["packages/xcode", "packages/swiftpm"])
    }

    @Test func reportsTheLibraryFoldersWithoutDeletingFromThem() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        try fixture.write(String(repeating: "x", count: 20_000), to: "Library/Logs/DiagnosticReports/a.ips", under: fixture.home)
        try fixture.write("y", to: "Library/Logs/DiagnosticReports/b.ips", under: fixture.home)
        try fixture.write("z", to: "Library/Developer/Xcode/DerivedData/Project-abc/z", under: fixture.home)

        let report = try fixture.makeCollector().run(schedule: .weekly, isDryRun: false, goneWorkspaces: [])

        let byName = Dictionary(uniqueKeysWithValues: report.reports.map { ($0.name, $0) })
        #expect(byName["diagnostic-reports"]?.count == 2)
        #expect(byName["diagnostic-reports"]?.bytes ?? 0 >= 20_000)
        #expect(byName["diagnostic-reports"]?.path == fixture.home.appending(path: "Library/Logs/DiagnosticReports").path)
        #expect(byName["xcode-derived-data"]?.count == 1)
        #expect(byName["xctest-devices"]?.count == 0)
        #expect(byName["xctest-devices"]?.bytes == 0)
        #expect(byName["coresimulator-caches"]?.bytes == 0)
        #expect(FileManager.default.fileExists(atPath: fixture.home.appending(path: "Library/Logs/DiagnosticReports/a.ips").path))
    }

    @Test func nonWeeklyRunsHaveNoReports() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }

        let report = try fixture.makeCollector().run(schedule: .nightly, isDryRun: false, goneWorkspaces: [])

        #expect(report.reports.isEmpty)
    }
}

@Suite struct FreeDiskReadingTests {
    @Test func usesTheImportantUsageReadingWhenItIsPositive() {
        let freeBytes = GarbageCollector.chooseFreeDiskBytes(
            importantUsageBytes: 990 * gigabyte, plainBytes: 101 * gigabyte)

        #expect(freeBytes == 990 * gigabyte)
    }

    @Test func usesThePlainReadingWhenTheImportantUsageReadingIsZero() {
        let freeBytes = GarbageCollector.chooseFreeDiskBytes(importantUsageBytes: 0, plainBytes: 101 * gigabyte)

        #expect(freeBytes == 101 * gigabyte)
    }

    @Test func usesThePlainReadingWhenTheImportantUsageReadingIsMissing() {
        let freeBytes = GarbageCollector.chooseFreeDiskBytes(importantUsageBytes: nil, plainBytes: 101 * gigabyte)

        #expect(freeBytes == 101 * gigabyte)
    }

    @Test func reportsNothingWhenNeitherReadingIsAvailable() {
        #expect(GarbageCollector.chooseFreeDiskBytes(importantUsageBytes: nil, plainBytes: nil) == nil)
    }

    @Test func keepsAGenuineZeroFromThePlainReading() {
        #expect(GarbageCollector.chooseFreeDiskBytes(importantUsageBytes: 0, plainBytes: 0) == 0)
    }
}

@Suite struct GarbageCollectorDryRunTests {
    /// Every path under `directory` with what it holds: file contents, a link's destination, or a marker for folders.
    private func describeTree(at directory: URL, excluding excludedPath: String) throws -> [String: String] {
        var description: [String: String] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: directory.path) where path != excludedPath {
            let url = directory.appending(path: path)
            let type = try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
            switch type {
            case .typeDirectory: description[path] = "folder"
            case .typeSymbolicLink:
                description[path] = "link to \(try FileManager.default.destinationOfSymbolicLink(atPath: url.path))"
            default: description[path] = "file " + (try Data(contentsOf: url)).base64EncodedString()
            }
        }
        return description
    }

    private func populate(_ fixture: CollectorFixture) throws -> WorkspaceID {
        let gone = try fixture.addWorkspace("/src/gone")
        try fixture.addWorkspace("/src/stale", lastUsedDaysAgo: 9)
        let ci = try fixture.addWorkspace("/src/ci", client: .ci)
        try fixture.addStage(gone, lastUsedDaysAgo: 0)
        try fixture.addStage(ci, lastUsedDaysAgo: 9)
        let busy = try fixture.addWorkspace("/src/busy")
        for number in 1...7 {
            try fixture.addResultsFolder(of: busy, jobNumber: number, finishedDaysAgo: 20)
        }
        try fixture.addEndedJobRecord(jobNumber: 20, endedDaysAgo: 30)
        try fixture.addSession(state: .ended, stateChangedDaysAgo: 30)
        try fixture.addSessionStage(state: .ended)
        try fixture.write("a", to: "packages/xcode/a/a.bin")
        try fixture.write("b", to: "packages/swiftpm/b.bin")
        try fixture.write("left over", to: ".trash/leftover/file.txt")
        try fixture.write("keep", to: "ci/marker.txt")
        try fixture.write("", to: "locks/gc.lock")
        try fixture.write("previous line\n", to: "gc.log")
        try fixture.addTestManagerContainer()
        try fixture.addHomeFile("\(attachments)/old", modifiedDaysAgo: 2)
        return gone
    }

    @Test func changesNothingButAppendsOneLogLineAndLeavesNoLockBehind() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let gone = try populate(fixture)
        let collector = fixture.makeCollector(freeBytes: 100 * gigabyte)
        var plannedRules: Set<GarbageCollectionRule> = []

        for schedule in [GarbageCollectionSchedule.nightly, .weekly] {
            let before = try describeTree(at: fixture.root, excluding: "gc.log")
            let logBefore = try String(contentsOf: fixture.paths.gcLogFile, encoding: .utf8)

            let report = try collector.run(schedule: schedule, isDryRun: true, goneWorkspaces: [gone])

            #expect(try describeTree(at: fixture.root, excluding: "gc.log") == before)
            let logAfter = try String(contentsOf: fixture.paths.gcLogFile, encoding: .utf8)
            #expect(logAfter.hasPrefix(logBefore))
            let appendedLines = logAfter.dropFirst(logBefore.count).split(separator: "\n")
            #expect(appendedLines.count == 1)
            #expect(appendedLines.first?.contains("dry_run=true") == true)
            #expect(!fixture.isGCLockHeld)
            #expect(report.isDryRun)
            #expect(report.freeBytesAfter > report.freeBytesBefore)
            plannedRules.formUnion(report.actions.filter { $0.decision == .delete }.map(\.rule))
        }
        #expect(plannedRules == Set(GarbageCollectionRule.allCases))
    }
}

@Suite struct GarbageCollectionReportTests {
    @Test func encodesTheKeysOfTheGcContract() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        let stale = try fixture.addWorkspace("/src/stale", lastUsedDaysAgo: 30)
        let report = try fixture.makeCollector().run(schedule: .weekly, isDryRun: true, goneWorkspaces: [])

        let json = try JSONSerialization.jsonObject(with: ContractJSON.makeEncoder().encode(report))
        let object = try #require(json as? [String: Any])

        #expect(
            Set(object.keys) == ["dry_run", "schedule", "free_bytes_before", "free_bytes_after", "actions", "reports"])
        #expect(object["schedule"] as? String == "weekly")
        let action = try #require((object["actions"] as? [[String: Any]])?.first)
        #expect(Set(action.keys) == ["rule", "root", "path", "bytes", "action", "reason"])
        #expect(action["path"] as? String == "workspaces/\(stale)")
        let directoryReport = try #require((object["reports"] as? [[String: Any]])?.first)
        #expect(Set(directoryReport.keys) == ["name", "path", "bytes", "count"])
    }
}

// MARK: - Old test files

private let testManagerContainer = "Library/Daemon Containers/0A1B2C3D-TEST"
private let attachments = "\(testManagerContainer)/Data/tmp/Attachments"
private let appTmp = "Library/Containers/dev.macnode.fixture/Data/tmp"
private let runnerTmp = "Library/Containers/dev.macnode.fixtureUITests.xctrunner/Data/tmp"

private extension CollectorFixture {
    func writePropertyList(_ entries: [String: String], to relativePath: String, under directory: URL) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: entries, format: .xml, options: 0)
        try write(String(decoding: data, as: UTF8.self), to: relativePath, under: directory)
    }

    /// An app in a stage that was used today, of a workspace that exists.
    func addStagedApp(_ name: String, bundleID: String) throws {
        let workspace = try addWorkspace("/src/staged")
        try addStage(workspace, lastUsedDaysAgo: 1)
        try writePropertyList(
            ["CFBundleIdentifier": bundleID],
            to: "\(workspace)/Debug/\(name).app/Contents/Info.plist", under: paths.stageRoot)
    }

    func addTestManagerContainer() throws {
        try writePropertyList(
            ["MCMMetadataIdentifier": "com.apple.testmanagerd"],
            to: "\(testManagerContainer)/.com.apple.containermanagerd.metadata.plist", under: home)
    }

    func addHomeFile(_ relativePath: String, modifiedDaysAgo: Double) throws {
        try write("temporary", to: relativePath, under: home)
        try FileManager.default.setAttributes(
            [.modificationDate: daysAgo(modifiedDaysAgo)], ofItemAtPath: home.appending(path: relativePath).path)
    }

    func existsInHome(_ relativePath: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: home.appending(path: relativePath).path)) != nil
    }

    func runGC(_ schedule: GarbageCollectionSchedule = .nightly, isDryRun: Bool = false) throws -> GarbageCollectionReport {
        try makeCollector().run(schedule: schedule, isDryRun: isDryRun, goneWorkspaces: [])
    }
}

private func testFileActions(_ report: GarbageCollectionReport) -> [PlannedAction] {
    report.actions.filter { $0.rule == .oldTestFiles }
}

@Suite struct GarbageCollectorOldTestFilesTests {
    @Test func deletesEntriesOverADayOldWhateverTheirNameInEveryTestFolder() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        try fixture.addStagedApp("Fixture", bundleID: "dev.macnode.fixture")
        try fixture.addStagedApp("FixtureUITests-Runner", bundleID: "dev.macnode.fixtureUITests.xctrunner")
        try fixture.addTestManagerContainer()
        for folder in [attachments, appTmp, runnerTmp] {
            try fixture.addHomeFile("\(folder)/any name at all", modifiedDaysAgo: 2)
            try fixture.addHomeFile("\(folder)/recent", modifiedDaysAgo: 0.5)
        }

        let report = try fixture.runGC()

        #expect(testFileActions(report).map(\.path) == [attachments, appTmp, runnerTmp])
        for action in testFileActions(report) {
            #expect(action.root == .home)
            #expect(action.decision == .delete)
            #expect(action.reason == "1 entries older than 24 hours")
            #expect(action.bytes > 0)
        }
        for folder in [attachments, appTmp, runnerTmp] {
            #expect(!fixture.existsInHome("\(folder)/any name at all"))
            #expect(fixture.existsInHome("\(folder)/recent"))
        }
        #expect(fixture.logLines.contains { $0.contains("delete rule=old-test-files path=home/\(appTmp) ") })
        #expect(!fixture.existsInHome(".trash"))
    }

    @Test(arguments: [GarbageCollectionSchedule.regular, .weekly])
    func runsOnlyNightly(schedule: GarbageCollectionSchedule) throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        try fixture.addStagedApp("Fixture", bundleID: "dev.macnode.fixture")
        try fixture.addHomeFile("\(appTmp)/old", modifiedDaysAgo: 2)

        let report = try fixture.runGC(schedule)

        #expect(testFileActions(report).isEmpty)
        #expect(fixture.existsInHome("\(appTmp)/old"))
    }

    @Test func aDryRunReportsAndChangesNothing() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        try fixture.addStagedApp("Fixture", bundleID: "dev.macnode.fixture")
        try fixture.addHomeFile("\(appTmp)/old", modifiedDaysAgo: 2)

        let report = try fixture.runGC(isDryRun: true)

        #expect(testFileActions(report).map(\.decision) == [.delete])
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.home.appending(path: appTmp).path) == ["old"])
    }

    @Test func theirBytesDoNotCountAsFreedOnTheBuildVolume() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        try fixture.addStagedApp("Fixture", bundleID: "dev.macnode.fixture")
        try fixture.addHomeFile("\(appTmp)/old", modifiedDaysAgo: 2)

        let report = try fixture.runGC(isDryRun: true)

        let buildVolumeBytes = report.actions.filter { $0.root == .macTest && $0.decision == .delete }.reduce(0) { $0 + $1.bytes }
        #expect(report.freeBytesAfter == report.freeBytesBefore + buildVolumeBytes)
    }

    @Test func areLeftAloneWhileAMacOSTestHoldsTheDesktop() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        try fixture.addStagedApp("Fixture", bundleID: "dev.macnode.fixture")
        try fixture.addHomeFile("\(appTmp)/old", modifiedDaysAgo: 2)
        let desktopLock = try fixture.hold(fixture.locks.lock(for: .macDesktop))
        defer { desktopLock.release() }

        let report = try fixture.runGC()

        #expect(testFileActions(report).map(\.decision) == [.skip])
        #expect(testFileActions(report).map(\.reason) == ["mac-desktop is in use"])
        #expect(fixture.existsInHome("\(appTmp)/old"))
    }

    @Test(arguments: ["..", ".", "../Preferences", "a/b", "", "has space"])
    func ignoresAHostileBundleID(bundleID: String) throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        try fixture.addStagedApp("Fixture", bundleID: bundleID)
        try fixture.addHomeFile("Library/Data/tmp/old", modifiedDaysAgo: 2)
        try fixture.addHomeFile("Library/Containers/Data/tmp/old", modifiedDaysAgo: 2)

        let report = try fixture.runGC()

        #expect(testFileActions(report).isEmpty)
        #expect(fixture.existsInHome("Library/Data/tmp/old"))
        #expect(fixture.existsInHome("Library/Containers/Data/tmp/old"))
    }

    @Test(arguments: ["Library/Containers/dev.macnode.fixture", appTmp])
    func refusesASymbolicLinkAndStillCleansTheOtherFolders(linkPath: String) throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        try fixture.addStagedApp("Fixture", bundleID: "dev.macnode.fixture")
        try fixture.addTestManagerContainer()
        try fixture.addHomeFile("\(attachments)/old", modifiedDaysAgo: 2)
        let target = fixture.base.appending(path: "outside", directoryHint: .isDirectory)
        let targetTail = appTmp.dropFirst(linkPath.count)
        try fixture.write("keep", to: "\(targetTail)/keep", under: target)
        try FileManager.default.setAttributes(
            [.modificationDate: daysAgo(2)], ofItemAtPath: target.appending(path: "\(targetTail)/keep").path)
        let link = fixture.home.appending(path: linkPath)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let report = try fixture.runGC()

        #expect(testFileActions(report).map(\.path) == [attachments, appTmp])
        #expect(testFileActions(report).map(\.decision) == [.delete, .skip])
        #expect(!fixture.existsInHome("\(attachments)/old"))
        #expect(FileManager.default.fileExists(atPath: target.appending(path: "\(targetTail)/keep").path))
    }

    @Test(arguments: [appTmp, attachments])
    func refusesAFolderReplacedByALinkJustBeforeTheDeletion(folderPath: String) throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        try fixture.addStagedApp("Fixture", bundleID: "dev.macnode.fixture")
        try fixture.addTestManagerContainer()
        try fixture.addHomeFile("\(folderPath)/old", modifiedDaysAgo: 2)
        let target = fixture.base.appending(path: "outside", directoryHint: .isDirectory)
        try fixture.write("keep", to: "old", under: target)
        try FileManager.default.setAttributes(
            [.modificationDate: daysAgo(2)], ofItemAtPath: target.appending(path: "old").path)
        let folder = fixture.home.appending(path: folderPath)
        var collector = fixture.makeCollector()
        collector.beforeDeletion = { _ in
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.createSymbolicLink(at: folder, withDestinationURL: target)
        }

        let report = try collector.run(schedule: .nightly, isDryRun: false, goneWorkspaces: [])

        #expect(testFileActions(report).map(\.decision) == [.skip])
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path) == ["old"])
    }

    @Test func aFolderThatCannotBeDeletedFromIsASkipAndGCGoesOn() throws {
        let fixture = try CollectorFixture()
        defer { fixture.remove() }
        try fixture.addStagedApp("Fixture", bundleID: "dev.macnode.fixture")
        try fixture.addTestManagerContainer()
        try fixture.addHomeFile("\(attachments)/old", modifiedDaysAgo: 2)
        try fixture.addHomeFile("\(appTmp)/old", modifiedDaysAgo: 2)
        // A file where the folder's trash belongs stops every deletion in that folder.
        try fixture.addHomeFile("\(testManagerContainer)/Data/tmp/Attachments/.trash", modifiedDaysAgo: 2)

        let report = try fixture.runGC()

        #expect(testFileActions(report).map(\.decision) == [.skip, .delete])
        #expect(fixture.existsInHome("\(attachments)/old"))
        #expect(!fixture.existsInHome("\(appTmp)/old"))
    }
}
