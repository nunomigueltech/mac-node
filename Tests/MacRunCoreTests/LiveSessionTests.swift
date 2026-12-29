import Foundation
import LiveCopyCore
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

    // MARK: The harness log

    @Test func aStartAddsItsLineAfterWhatEarlierCopiesWrote() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = CopyFiles(
            requestFIFO: directory.appending(path: "fifo"), replyFile: directory.appending(path: "replies"),
            harnessLog: directory.appending(path: "log"))
        try Data("HARNESS END footprint 1044940528\n".utf8).write(to: files.harnessLog)
        let launch = CopyLaunch(
            executable: URL(filePath: "/usr/bin/true"), arguments: [], harness: URL(filePath: "/dev/null"),
            limitSeconds: 60)

        let copy = try launch.spawn(files: files)
        copy.stop(log: { _ in })

        let log = try String(contentsOf: files.harnessLog, encoding: .utf8)
        #expect(log.hasPrefix("HARNESS END footprint 1044940528\n\(CopyEnd.startLine)\n"))
        #expect(CopyEnd.explanation(ofHarnessLog: log) == nil)
    }

    @Test func aBadByteInTheLogDoesNotLoseTheMemoryReason() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = CopyFiles(
            requestFIFO: directory.appending(path: "fifo"), replyFile: directory.appending(path: "replies"),
            harnessLog: directory.appending(path: "log"))
        try (Data([0xFF, 0x0A]) + Data("HARNESS END footprint 1044940528\n".utf8)).write(to: files.harnessLog)

        // Nothing reads the pipe, as when the copy has exited.
        let error = #expect(throws: LiveCopyError.self) {
            try LiveCopyPipe(files: files).exchange(.hello, timeoutSeconds: 1)
        }

        #expect(error?.description.contains("ended for its memory") == true)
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
    }

    @Test func runsATrialBuildUnderTheAppsOwnLiveID() throws {
        let environment = try SessionTestEnvironment()
        var trial = liveApp
        trial.bundleID = "com.carrelwriter.trial.swap-notes"
        let id = try environment.createSession(target: .live, app: trial)

        _ = environment.makeKeeper().run(id)

        #expect(environment.liveCopies.preparedBundleIDs == ["com.carrelwriter.live-1"])
        #expect(try environment.store.readStoredStatus(id).app.bundleID == "com.carrelwriter.live-1")
    }

    @Test(arguments: ["com.carrelwriter", "com.carrelwriter.trial.swap-notes"])
    func runsTheAppAndItsTrialBuildsLive(_ bundleID: String) {
        #expect(LiveCopy.supportsLive(bundleID))
    }

    @Test(arguments: [
        "com.carrelwriter.swap", "com.carrelwriter.trial.a.b", "com.carrelwriter.trial.", "com.carrelwriterx",
        "com.carrelwriter.live-1",
    ])
    func runsNoOtherBuildLive(_ bundleID: String) {
        #expect(!LiveCopy.supportsLive(bundleID))
    }

    @Test func picksTheCatalystHarnessForAnAppWithIOSCode() {
        #expect(LiveCopy.harnessFileName(forInfoPlist: ["UIDeviceFamily": [2]]) == "libInject-catalyst.dylib")
        #expect(LiveCopy.harnessFileName(forInfoPlist: [:]) == "libInject.dylib")
    }

    @Test func takesASharedSlotAfterItsOwnAndNamesTheCopyFromFive() throws {
        let environment = try SessionTestEnvironment()
        let others = try Resource.liveSlots.map {
            try environment.holdResource($0, as: LockHolder(owner: .session(id: "s-20261214-080000-deadbe"), client: .agent, since: sessionTestStart))
        }
        defer { others.forEach { $0.release() } }
        let id = try environment.createSession(target: .live, app: liveApp)

        _ = environment.makeKeeper().run(id)

        let status = try environment.store.readStoredStatus(id)
        #expect(status.resource == "shared-slot-1")
        #expect(status.app.bundleID == "com.carrelwriter.live-5")
    }

    @Test(arguments: ["exit 92", "signal 9"])
    func endsTheSessionWhenTheCopyEndsWithoutHavingCrashed(_ exit: String) throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .live, app: liveApp)
        let copies = environment.liveCopies

        _ = environment.makeKeeper(onSleep: { copies.startedCopies.first?.exit = exit }).run(id)

        #expect(try environment.store.readStoredStatus(id).endReason == .appExited)
    }

    @Test func keepsTheSessionWithoutAnAppWhenTheCopyCrashes() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .live, app: liveApp)
        let store = environment.store
        let copies = environment.liveCopies
        nonisolated(unsafe) var statusAfterTheCrash: SessionStatus?

        _ = environment.makeKeeper(onSleep: {
            guard copies.startedCopies.first?.isStopped == true else {
                copies.startedCopies.first?.exit = "exit 91"
                return
            }
            statusAfterTheCrash = try? store.readStoredStatus(id)
            try? store.requestEnd(id)
        }).run(id)

        #expect(statusAfterTheCrash?.state == .active)
        #expect(statusAfterTheCrash?.app.pid == nil)
        #expect(try store.readStoredStatus(id).endReason == .endedByClient)
    }

    @Test func theIdleLimitEndsASessionWhoseAppCrashedAndFreesItsSlot() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .live, app: liveApp)
        let copies = environment.liveCopies

        _ = environment.makeKeeper(onSleep: { copies.startedCopies.first?.exit = "exit 91" }).run(id)

        #expect(try environment.store.readStoredStatus(id).endReason == .idle)
        let slot = try environment.holdResource(
            .liveSlot1, as: LockHolder(owner: .session(id: "s-20261214-080000-deadbe"), client: .agent, since: sessionTestStart))
        slot.release()
    }

    // MARK: Proving that a build stays hidden

    private let passingLog = """
        HARNESS window class=Inject.UnknownProofPanel NEVER ORDERED IN
        HARNESS window class=Inject.UnknownProofWindow NEVER ORDERED IN
        HARNESS window class=SwiftUI.AppKitWindow shown-transparent
        HARNESS PROVE block appWindow class=SwiftUI.AppKitWindow visible=true onScreenInServer=true
        HARNESS childAdded parent=SwiftUI.AppKitWindow
        HARNESS PROVE block database temporary=true path=/container/tmp/run/carrel.sqlite
        HARNESS PROVE block alive unknownPanel onScreenInServer=false
        """

    @Test func aProofReadsOnlyTheCopyThatStartedLast() {
        let log = "half a line\(CopyEnd.startLine)\nold\n\(CopyEnd.startLine)\nnew"

        #expect(CopyEnd.lines(ofLastCopyIn: log) == [Substring(CopyEnd.startLine), "new"])
        #expect(CopyEnd.lines(ofLastCopyIn: "no start\nline") == ["no start", "line"])
    }

    @Test func aCatalystProofAlsoNeedsTheRefusedSubclassOfTheAppsWindow() {
        let refused = passingLog + "\nHARNESS window class=UnknownProofRelative NEVER ORDERED IN"

        #expect(LiveCopy.findBlockProofProblem(log: refused, exitStatus: "exit 0", isCatalyst: true) == nil)
        #expect(LiveCopy.findBlockProofProblem(log: passingLog, exitStatus: "exit 0", isCatalyst: true) != nil)
    }

    @Test func acceptsAProofThatShowsTheAppsWindowAndNoOther() {
        #expect(LiveCopy.findBlockProofProblem(log: passingLog, exitStatus: "exit 0") == nil)
    }

    @Test(arguments: [
        ("onScreenInServer=true", "onScreenInServer=false"),
        ("alive unknownPanel onScreenInServer=false", "alive unknownPanel onScreenInServer=true"),
        ("UnknownProofPanel NEVER ORDERED IN", "UnknownProofPanel ordered"),
        ("childAdded parent=SwiftUI.AppKitWindow", "childAdded parent=none"),
        ("PROVE block database", "PROVE block nothing"),
        ("temporary=true", "temporary=false"),
    ])
    func refusesAProofWithOneCheckMissing(_ passing: String, _ failing: String) {
        let log = passingLog.replacingOccurrences(of: passing, with: failing)

        #expect(LiveCopy.findBlockProofProblem(log: log, exitStatus: "exit 0") != nil)
    }

    @Test func namesTheDatabaseThatAProofFoundOutsideTheTemporaryFolder() {
        let log = passingLog + "\nHARNESS PROVE block database temporary=false path=/container/Application Support/carrel.sqlite"

        #expect(
            LiveCopy.findBlockProofProblem(log: log, exitStatus: "exit 0")?
                .hasSuffix("/container/Application Support/carrel.sqlite") == true)
    }

    @Test(arguments: [
        "com.apple.security.temporary-exception.files.home-relative-path.read-write", "keychain-access-groups",
        "com.apple.developer.icloud-services", "com.apple.developer.ubiquity-kvstore-identifier",
    ])
    func refusesAnEntitlementThatReachesOutOfTheCopysContainer(_ entitlement: String) {
        let entitlements: [String: Any] = ["com.apple.security.app-sandbox": true, entitlement: ["value"]]

        #expect(LiveCopy.findEntitlementsProblem(entitlements)?.contains(entitlement) == true)
    }

    private let readEverything = "com.apple.security.temporary-exception.files.absolute-path.read-only"

    @Test func acceptsTheExceptionsThatXcodeAddsToABuildForTesting() {
        let entitlements: [String: Any] = [
            "com.apple.security.app-sandbox": true, readEverything: ["/"],
            "com.apple.security.temporary-exception.mach-lookup.global-name": ["com.apple.testmanagerd"],
        ]

        #expect(LiveCopy.findEntitlementsProblem(entitlements) == nil)
    }

    @Test func refusesAnotherValueOfAnExceptionThatXcodeAdds() {
        let entitlements: [String: Any] = [
            "com.apple.security.app-sandbox": true, readEverything: ["/Users/writer/Library/"],
        ]

        #expect(LiveCopy.findEntitlementsProblem(entitlements) != nil)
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

    @Test func aDevelopmentRootRefusesWhatWouldTouchProductionsSimulatorsAndCaches() throws {
        let root = try makeTemporaryDirectory()
        let paths = MacTestPaths(
            root: root, stageRoot: root, userTemporaryDirectory: root, homeDirectory: root, isDevelopmentRoot: true)

        for arguments in [["reap"], ["sims-setup"], ["gc", "--nightly", "--dry-run"]] {
            #expect(MacRunMain.run(arguments: arguments, paths: paths) == 77, "\(arguments)")
        }
    }

    @Test func followsLinksBeforeItChecksTheDevelopmentRootsPlace() throws {
        let folder = try makeTemporaryDirectory()
        let outside = try makeTemporaryDirectory()
        let link = folder.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        #expect(
            MacTestPaths.resolvingLinks(link.appending(path: "new")).path
                == MacTestPaths.resolvingLinks(outside).appending(path: "new").path)
    }

    @Test func refusesACopyThatCouldOpenTheOwnersLibrary() {
        let sandboxed: [String: Any] = ["com.apple.security.app-sandbox": true]
        let grouped = sandboxed.merging(["com.apple.security.application-groups": ["group"]]) { first, _ in first }

        #expect(LiveCopy.findEntitlementsProblem(sandboxed) == nil)
        #expect(LiveCopy.findEntitlementsProblem([:]) != nil)
        #expect(LiveCopy.findEntitlementsProblem(grouped) != nil)
    }

    @Test func refusesTheActionsALiveSessionCannotDo() {
        #expect(UIOperation.tree(maxDepth: nil).isSupported(on: .live))
        #expect(!UIOperation.reset.isSupported(on: .live))
        #expect(UIOperation.terminate.isSupported(on: .live))
        #expect(UIOperation.launch(arguments: []).isSupported(on: .live))
        #expect(UIOperation.logs(maxBytes: 1).isSupported(on: .live))
        #expect(UIOperation.windowResize(width: 900, height: 700).isSupported(on: .live))
    }

    @Test func givesALiveCopyAPreparedDataSetOrAnEmptyStore() {
        #expect(CopyLaunch.arguments(fixture: "plan").contains("--fixture=plan"))
        #expect(CopyLaunch.arguments(fixture: nil).contains("--clean-store"))
        #expect(CopyLaunch.arguments(fixture: nil).first == "-ApplePersistenceIgnoreState")
    }

    @Test func addsTheKeptStoreAndTheCallersArgumentsAfterItsOwn() {
        let arguments = CopyLaunch.arguments(fixture: nil, keptStore: "s-1", extra: ["--appearance=dark"])

        #expect(arguments.suffix(2) == ["--kept-store=s-1", "--appearance=dark"])
    }

    @Test(arguments: ["--appearance=dark", "--short-export-sheet", "--window-width=900", "--value="])
    func takesAnOptionAsALaunchArgument(_ argument: String) throws {
        try CopyLaunch.checkLaunchArguments([argument])
    }

    @Test(arguments: [
        "--", "-ApplePersistenceIgnoreState", "NO", "/tmp/book.md", "--clean-store", "--fixture=plan", "--fixture",
        "--kept-store=other", "--render-screens", "--workshop-keep", "--swap-erase",
    ])
    func refusesALaunchArgumentThatCouldChangeTheCopysDataOrWayOfRunning(_ argument: String) {
        #expect(throws: LiveCopyError.self) { try CopyLaunch.checkLaunchArguments(["--appearance=dark", argument]) }
    }
}
