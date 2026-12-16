import Foundation
import Testing
import UICore

@testable import MacRunCore

private let appPath = "/Volumes/Build/mac-test/Fixture.app"
private let recorded = ExpectedTarget(pid: 4321, bundleID: "dev.macnode.fixture", appPath: appPath)

struct DeadSessionSweepDecisionTests {
    @Test func terminatesTheProcessWhenEverythingMatches() {
        let observed = ObservedProcess(pid: 4321, bundleID: "dev.macnode.fixture", executablePath: "\(appPath)/Contents/MacOS/Fixture")

        #expect(DeadSessionSweep.decide(recorded: recorded, observed: observed) == .terminate)
    }

    @Test func leavesAProcessThatIsNotRunning() {
        guard case .leaveRunning = DeadSessionSweep.decide(recorded: recorded, observed: nil) else {
            Issue.record("expected leaveRunning")
            return
        }
    }

    @Test func leavesAProcessWithAnotherBundleIdentifier() {
        let observed = ObservedProcess(pid: 4321, bundleID: "com.apple.finder", executablePath: "\(appPath)/Contents/MacOS/Fixture")

        guard case .leaveRunning(let reason) = DeadSessionSweep.decide(recorded: recorded, observed: observed) else {
            Issue.record("expected leaveRunning")
            return
        }
        #expect(reason.contains("com.apple.finder"))
    }

    @Test func leavesAProcessWithoutABundleIdentifier() {
        let observed = ObservedProcess(pid: 4321, bundleID: nil, executablePath: "\(appPath)/Contents/MacOS/Fixture")

        #expect(DeadSessionSweep.decide(recorded: recorded, observed: observed) != .terminate)
    }

    @Test func leavesAProcessWhoseExecutableIsOutsideTheAppPath() {
        let observed = ObservedProcess(pid: 4321, bundleID: "dev.macnode.fixture", executablePath: "/usr/bin/yes")

        #expect(DeadSessionSweep.decide(recorded: recorded, observed: observed) != .terminate)
    }

    @Test func leavesAProcessWhoseExecutableOnlySharesAPrefixWithTheAppPath() {
        let observed = ObservedProcess(
            pid: 4321, bundleID: "dev.macnode.fixture", executablePath: "\(appPath)Evil/Contents/MacOS/Fixture")

        #expect(DeadSessionSweep.decide(recorded: recorded, observed: observed) != .terminate)
    }

    @Test func leavesAProcessWithoutAnExecutablePath() {
        let observed = ObservedProcess(pid: 4321, bundleID: "dev.macnode.fixture", executablePath: nil)

        #expect(DeadSessionSweep.decide(recorded: recorded, observed: observed) != .terminate)
    }

    @Test func leavesAProcessWhenTheRecordedAppPathIsASymlink() {
        let symlinkedApp = ExpectedTarget(pid: 4321, bundleID: "dev.macnode.fixture", appPath: "/tmp/link/Fixture.app")
        // Observed executable paths are real paths, so a recorded symlink never matches: conservative.
        let observed = ObservedProcess(pid: 4321, bundleID: "dev.macnode.fixture", executablePath: "\(appPath)/Contents/MacOS/Fixture")

        #expect(DeadSessionSweep.decide(recorded: symlinkedApp, observed: observed) != .terminate)
    }

    @Test func leavesAProcessWithAnotherPid() {
        let observed = ObservedProcess(pid: 4322, bundleID: "dev.macnode.fixture", executablePath: "\(appPath)/Contents/MacOS/Fixture")

        #expect(DeadSessionSweep.decide(recorded: recorded, observed: observed) != .terminate)
    }
}

struct ProcessObserverTests {
    @Test func observesTheRunningTestProcess() throws {
        let observed = try #require(ProcessObserver.observe(pid: getpid()))

        #expect(observed.pid == getpid())
        #expect(observed.executablePath?.hasPrefix("/") == true)
    }

    @Test func observesNothingForAPidThatDoesNotExist() {
        #expect(ProcessObserver.observe(pid: Int32.max - 1) == nil)
    }

    @Test func findsTheNearestAppAroundAnExecutable() {
        let executable = URL(filePath: "/Applications/Outer.app/Contents/Helpers/Inner.app/Contents/MacOS/inner")

        #expect(ProcessObserver.enclosingApp(of: executable)?.path == "/Applications/Outer.app/Contents/Helpers/Inner.app")
        #expect(ProcessObserver.enclosingApp(of: URL(filePath: "/usr/bin/yes")) == nil)
    }
}

struct DeadSessionSweeperTests {
    private func makeSweeper(
        _ environment: SessionTestEnvironment, observed: ObservedProcess?, reports: ReportBox
    ) -> DeadSessionSweeper {
        let clock = environment.clock
        return DeadSessionSweeper(
            store: environment.store, appControl: environment.appControl, now: { clock.now },
            observeProcess: { _ in observed }, report: reports.add)
    }

    private func createDeadMacSession(_ environment: SessionTestEnvironment, pid: Int32?) throws -> SessionID {
        let id = try environment.createSession(target: .mac, app: SessionApp(path: appPath, bundleID: "dev.macnode.fixture", executableName: "Fixture"))
        var status = try environment.store.readStoredStatus(id)
        status.state = .active
        status.app.pid = pid
        try environment.store.writeStatus(status, for: id)
        return id
    }

    @Test func terminatesTheAppOfADeadSessionOnAFullMatchAndMarksItEnded() throws {
        let environment = try SessionTestEnvironment()
        let id = try createDeadMacSession(environment, pid: 4321)
        let observed = ObservedProcess(pid: 4321, bundleID: "dev.macnode.fixture", executablePath: "\(appPath)/Contents/MacOS/Fixture")

        try makeSweeper(environment, observed: observed, reports: ReportBox()).sweepAll()

        #expect(environment.tools.calls(of: "macui terminate").map(\.arguments) == [[
            "terminate", "--pid", "4321", "--bundle-id", "dev.macnode.fixture", "--app-path", appPath,
        ]])
        let status = try environment.store.readStoredStatus(id)
        #expect(status.state == .ended)
        #expect(status.endReason == .keeperDied)
    }

    @Test func deletesTheInternalFolderOfADeadSessionAfterStoppingItsApp() throws {
        let environment = try SessionTestEnvironment()
        let id = try createDeadMacSession(environment, pid: 4321)
        let internalDirectory = environment.store.files(for: id).internalDirectory
        try FileManager.default.createDirectory(
            at: internalDirectory.appending(path: "app"), withIntermediateDirectories: true)
        try Data("log".utf8).write(to: internalDirectory.appending(path: "app-output.log"))
        let observed = ObservedProcess(pid: 4321, bundleID: "dev.macnode.fixture", executablePath: "\(appPath)/Contents/MacOS/Fixture")

        try makeSweeper(environment, observed: observed, reports: ReportBox()).sweepAll()

        #expect(!FileManager.default.fileExists(atPath: internalDirectory.path))
        #expect(FileManager.default.fileExists(atPath: environment.store.files(for: id).state.path))
    }

    @Test func leavesTheInternalFolderOfALiveSessionAlone() throws {
        let environment = try SessionTestEnvironment()
        let id = try createDeadMacSession(environment, pid: nil)
        let internalDirectory = environment.store.files(for: id).internalDirectory
        try FileManager.default.createDirectory(at: internalDirectory, withIntermediateDirectories: true)
        let keeperLock = try #require(try LockAcquisition.tryAcquire(environment.store.sessionLock(for: id), holder: nil))
        defer { keeperLock.release() }

        try makeSweeper(environment, observed: nil, reports: ReportBox()).sweepAll()

        #expect(FileManager.default.fileExists(atPath: internalDirectory.path))
    }

    @Test func doesNotTouchAProcessThatIsNotTheApp() throws {
        let environment = try SessionTestEnvironment()
        let id = try createDeadMacSession(environment, pid: 4321)
        let reports = ReportBox()
        let observed = ObservedProcess(pid: 4321, bundleID: "com.apple.finder", executablePath: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder")

        try makeSweeper(environment, observed: observed, reports: reports).sweepAll()

        #expect(environment.tools.calls.isEmpty)
        #expect(try environment.store.readStoredStatus(id).endReason == .keeperDied)
        #expect(reports.lines.contains { $0.contains("Leaving process 4321") })
    }

    @Test func marksADeadSessionWithoutAPidEndedWithoutCallingMacUI() throws {
        let environment = try SessionTestEnvironment()
        let id = try createDeadMacSession(environment, pid: nil)

        try makeSweeper(environment, observed: nil, reports: ReportBox()).sweepAll()

        #expect(environment.tools.calls.isEmpty)
        #expect(try environment.store.readStoredStatus(id).state == .ended)
    }

    @Test func leavesLiveSessionsAndFreshStartingSessionsAlone() throws {
        let environment = try SessionTestEnvironment()
        let live = try createDeadMacSession(environment, pid: 4321)
        let liveLock = try #require(try LockAcquisition.tryAcquire(environment.store.sessionLock(for: live), holder: nil))
        defer { liveLock.release() }
        let fresh = try environment.createSession(target: .mac)

        try makeSweeper(environment, observed: ObservedProcess(pid: 4321, bundleID: nil, executablePath: nil), reports: ReportBox()).sweepAll()

        #expect(try environment.store.readStoredStatus(live).state == .active)
        #expect(try environment.store.readStoredStatus(fresh).state == .starting)
        #expect(environment.tools.calls.isEmpty)
    }

    @Test func leavesEndedSessionsAlone() throws {
        let environment = try SessionTestEnvironment()
        let id = try createDeadMacSession(environment, pid: 4321)
        var status = try environment.store.readStoredStatus(id)
        status.state = .ended
        status.endReason = .idle
        try environment.store.writeStatus(status, for: id)

        try makeSweeper(environment, observed: ObservedProcess(pid: 4321, bundleID: "dev.macnode.fixture", executablePath: "\(appPath)/Contents/MacOS/Fixture"), reports: ReportBox()).sweepAll()

        #expect(try environment.store.readStoredStatus(id) == status)
        #expect(environment.tools.calls.isEmpty)
    }

    @Test func leavesTheSimulatorCopyOfADeadIOSSessionToThePool() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .ios)
        var status = try environment.store.readStoredStatus(id)
        status.state = .active
        try environment.store.writeStatus(status, for: id)

        try makeSweeper(environment, observed: nil, reports: ReportBox()).sweepAll()

        #expect(environment.tools.calls.isEmpty)
        #expect(try environment.store.readStoredStatus(id).endReason == .keeperDied)
    }

    @Test func stillEndsTheSessionWhenMacUIRefusesToTerminate() throws {
        let environment = try SessionTestEnvironment()
        let id = try createDeadMacSession(environment, pid: 4321)
        environment.tools.fail("macui terminate", exitStatus: 77, standardError: "refused")
        let reports = ReportBox()
        let observed = ObservedProcess(pid: 4321, bundleID: "dev.macnode.fixture", executablePath: "\(appPath)/Contents/MacOS/Fixture")

        try makeSweeper(environment, observed: observed, reports: reports).sweepAll()

        #expect(try environment.store.readStoredStatus(id).state == .ended)
        #expect(reports.lines.contains { $0.contains("Could not stop the app of dead session") })
    }
}

final class ReportBox: @unchecked Sendable {
    private let stateLock = NSLock()
    private var collected: [String] = []

    var lines: [String] { stateLock.withLock { collected } }

    @Sendable func add(_ line: String) {
        stateLock.withLock { collected.append(line) }
    }
}
