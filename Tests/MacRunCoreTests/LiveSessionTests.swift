import Foundation
import Testing
import UICore
import XCDriverCore

@testable import MacRunCore

private let liveApp: SessionApp = {
    var app = sessionTestApp
    app.bundleID = LiveCopy.supportedBundleID
    return app
}()

struct LiveSessionTests {
    // MARK: Matching replies

    private func line(_ id: String, _ message: String) throws -> Data {
        try DriverJSON.encode(DriverResponse(id: id, exitCode: 0, message: message))
    }

    @Test func findsTheReplyWithTheRequestsIDAmongOtherLines() throws {
        let newline = Data("\n".utf8)
        let replies = try Data("noise\n".utf8) + line("old", "a") + newline + line("new", "b") + newline

        #expect(LiveCopyPipe.findReply(to: "new", in: replies)?.message == "b")
    }

    @Test func leavesOutAReplyThatIsStillBeingWritten() throws {
        #expect(LiveCopyPipe.findReply(to: "new", in: try line("new", "b")) == nil)
    }

    // MARK: Slots and the end of the copy

    @Test func takesTheNextFreeSlotAndNamesTheCopyAfterIt() throws {
        let environment = try SessionTestEnvironment()
        let other = try environment.holdResource(.liveSlot1, as: LockHolder(owner: .session(id: "s-20261214-080000-deadbe"), client: .agent, since: sessionTestStart))
        defer { other.release() }
        let id = try environment.createSession(target: .live, app: liveApp)

        _ = environment.makeKeeper().run(id)

        let status = try environment.store.readStoredStatus(id)
        #expect(status.resource == "live-slot-2")
        #expect(status.app.bundleID == "com.carrelwriter.live-2")
        #expect(status.app.pid == 4242)
        #expect(status.endReason == .idle)
        #expect(environment.liveCopies.startedCopies.first?.isStopped == true)
        #expect(!LockAcquisition.isHeld(environment.locks.lock(for: .macDesktop)))
    }

    @Test func endsTheSessionWhenTheCopyExits() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .live, app: liveApp)
        let copies = environment.liveCopies

        _ = environment.makeKeeper(onSleep: { copies.startedCopies.first?.exit = "signal 9" }).run(id)

        #expect(try environment.store.readStoredStatus(id).endReason == .appExited)
    }

    // MARK: Taking turns with the desktop

    private func turn(_ environment: SessionTestEnvironment) -> DesktopTurn {
        DesktopTurn(paths: environment.paths, now: { sessionTestStart })
    }

    @Test func givesNoTurnWhileADesktopJobHasTheDesktop() throws {
        let environment = try SessionTestEnvironment()
        let holder = LockHolder(owner: .job(id: "20261214-080000-deadbe"), client: .ci, since: sessionTestStart)
        let held = try environment.holdResource(.macDesktop, as: holder)
        defer { held.release() }

        #expect(throws: CommandLineError.self) { try turn(environment).take() }
    }

    @Test func givesNoTurnWhileAJobWaitsForTheDesktop() throws {
        let environment = try SessionTestEnvironment()
        let runner = try environment.addWaitingJob("20261214-080000-deadbe", waitingFor: ["mac-desktop"])
        defer { runner.release() }

        #expect(throws: CommandLineError.self) { try turn(environment).take() }
        #expect(!LockAcquisition.isHeld(environment.locks.lock(for: .macDesktop)))
    }

    @Test func liveSessionsShareATurnThatKeepsDesktopJobsOut() throws {
        let environment = try SessionTestEnvironment()
        let first = try turn(environment).take()
        let second = try turn(environment).take()
        let lock = environment.locks.lock(for: .macDesktop)

        #expect(try LockAcquisition.tryAcquire(lock, holder: nil) == nil)
        first.release()
        second.release()
        #expect(!LockAcquisition.isHeld(lock))
    }

    // MARK: Proving that a build stays hidden

    private let passingLog = """
        HARNESS window class=Inject.UnknownProofPanel NEVER ORDERED IN
        HARNESS window class=Inject.UnknownProofWindow NEVER ORDERED IN
        HARNESS window class=SwiftUI.AppKitWindow shown-transparent
        HARNESS PROVE block appWindow class=SwiftUI.AppKitWindow visible=true onScreenInServer=true
        HARNESS childAdded parent=SwiftUI.AppKitWindow
        HARNESS PROVE block alive unknownPanel onScreenInServer=false
        """

    @Test func acceptsAProofThatShowsTheAppsWindowAndNoOther() {
        #expect(LiveCopy.findBlockProofProblem(log: passingLog, exitStatus: "exit 0") == nil)
    }

    @Test(arguments: [
        ("onScreenInServer=true", "onScreenInServer=false"),
        ("alive unknownPanel onScreenInServer=false", "alive unknownPanel onScreenInServer=true"),
        ("UnknownProofPanel NEVER ORDERED IN", "UnknownProofPanel ordered"),
        ("childAdded parent=SwiftUI.AppKitWindow", "childAdded parent=none"),
    ])
    func refusesAProofWithOneCheckMissing(_ passing: String, _ failing: String) {
        let log = passingLog.replacingOccurrences(of: passing, with: failing)

        #expect(LiveCopy.findBlockProofProblem(log: log, exitStatus: "exit 0") != nil)
    }

    @Test func refusesAProofThatDidNotEndWell() {
        #expect(LiveCopy.findBlockProofProblem(log: passingLog, exitStatus: "signal 9") != nil)
        #expect(!LiveCopy.isWatchdogProven(log: "HARNESS FIRED visible-window", exitStatus: "exit 0"))
        #expect(LiveCopy.isWatchdogProven(log: "HARNESS FIRED visible-window", exitStatus: "exit 97"))
    }

    // MARK: Leaving live sessions alone, and staying out of production

    @Test func stopsNothingOfARunningLiveSessionInTheStage() {
        let stage = URL(fileURLWithPath: "/stage", isDirectory: true)
        let events = EventLog()
        let desktop = FakeDesktop(eventLog: events)
        desktop.setProcesses([
            RunningProcess(name: "Fixture", pid: 1, executablePath: "/stage/sessions/live/Fixture.app/Contents/MacOS/Fixture"),
            RunningProcess(name: "Fixture", pid: 2, executablePath: "/stage/ws1/Fixture.app/Contents/MacOS/Fixture"),
        ])

        desktop.preparation.stopLeftoversInStage(
            root: stage, keeping: [stage.appending(path: "sessions/live", directoryHint: .isDirectory)], log: { _ in })

        #expect(events.events == ["quit 2"])
    }

    @Test func aDevelopmentBuildStartsNoLiveSessionOnTheProductionRoot() {
        #expect(throws: CommandLineError.self) { try MacRun.requireDevelopmentRoot(.production) }
    }

    @Test func refusesTheActionsALiveSessionCannotDo() {
        #expect(UIOperation.tree(maxDepth: nil).isSupported(on: .live))
        #expect(!UIOperation.reset.isSupported(on: .live))
        #expect(!UIOperation.terminate.isSupported(on: .live))
        #expect(!UIOperation.logs(maxBytes: 1).isSupported(on: .live))
    }

    @Test func givesALiveCopyAPreparedDataSetOrAnEmptyStore() {
        #expect(LiveCopy.launchArguments(fixture: "plan").contains("--fixture=plan"))
        #expect(LiveCopy.launchArguments(fixture: nil).contains("--clean-store"))
        #expect(LiveCopy.launchArguments(fixture: nil).first == "-ApplePersistenceIgnoreState")
    }
}
