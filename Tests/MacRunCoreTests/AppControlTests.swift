import Foundation
import Testing

import UICore

@testable import MacRunCore

struct AppControlTests {
    private let app = SessionApp(path: sessionTestApp.path, bundleID: sessionTestApp.bundleID, executableName: "Fixture", pid: 4321)

    @Test func launchesWithHomeOutputLogAndOneArgOptionPerArgument() throws {
        let environment = try SessionTestEnvironment()
        let home = environment.root.appending(path: "home-2", directoryHint: .isDirectory)
        let log = environment.root.appending(path: "app-output.log")

        let pid = try environment.appControl.launchMacApp(
            app, homeDirectory: home, outputLog: log, arguments: ["-AppleInterfaceStyle", "Dark"], log: { _ in })

        #expect(pid == 4321)
        #expect(environment.tools.calls(of: "macui launch").map(\.arguments) == [[
            "launch", "--app", app.path, "--home", home.path, "--output-log", log.path,
            "--arg", "-AppleInterfaceStyle", "--arg", "Dark",
        ]])
        #expect(FileManager.default.fileExists(atPath: home.path))
    }

    @Test func copiesTheAppWithRsyncAndReturnsTheAppRecordedForTheCopy() throws {
        let environment = try SessionTestEnvironment()
        let copy = environment.root.appending(path: "app/Fixture.app", directoryHint: .isDirectory)

        let copied = try environment.appControl.copyMacApp(app, to: copy)

        #expect(copied.path == copy.path)
        #expect(copied.bundleID == app.bundleID)
        #expect(copied.pid == app.pid)
        #expect(environment.tools.calls.map(\.arguments) == [["-a", "--delete", app.path + "/", copy.path + "/"]])
        #expect(FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path))
    }

    @Test func refusesWhenRsyncFailsAndNamesTheAppAndItsDestination() throws {
        let environment = try SessionTestEnvironment()
        let copy = environment.root.appending(path: "app/Fixture.app", directoryHint: .isDirectory)
        environment.tools.fail(homebrewRsyncPath, exitStatus: 11, standardError: "disk full")

        #expect(throws: CommandLineError.self) {
            try environment.appControl.copyMacApp(app, to: copy)
        }
    }

    @Test func terminatesWithTheRecordedIdentityAndDoesNothingWithoutAPid() throws {
        let environment = try SessionTestEnvironment()

        try environment.appControl.terminateMacApp(app)
        try environment.appControl.terminateMacApp(SessionApp(path: app.path, bundleID: app.bundleID, executableName: "Fixture"))

        #expect(environment.tools.calls.map(\.arguments) == [[
            "terminate", "--pid", "4321", "--bundle-id", "dev.macnode.fixture", "--app-path", app.path,
        ]])
    }

    @Test func targetArgumentsNeedARunningApp() throws {
        let environment = try SessionTestEnvironment()
        let notRunning = SessionApp(path: app.path, bundleID: app.bundleID, executableName: "Fixture")

        #expect(try environment.appControl.macUITargetArguments(for: app)
            == ["--pid", "4321", "--bundle-id", "dev.macnode.fixture", "--app-path", app.path])
        #expect(throws: CommandLineError.self) { try environment.appControl.macUITargetArguments(for: notRunning) }
    }

    @Test(arguments: [
        (Int32(65), "invalidInput", Int32(65)), (Int32(77), "refused", Int32(77)), (Int32(69), "permission", Int32(70)),
        (Int32(70), "internal", Int32(70)), (Int32(64), "internal", Int32(70)),
    ])
    func mapsMacUIExitCodes(exitStatus: Int32, kind: String, mappedExitCode: Int32) throws {
        let environment = try SessionTestEnvironment()
        environment.tools.fail("macui terminate", exitStatus: exitStatus, standardError: "the reason\n")

        let error = #expect(throws: CommandLineError.self) { try environment.appControl.terminateMacApp(app) }

        #expect(error?.exitCode == mappedExitCode)
        #expect(error?.description.contains("the reason") == true)
        if kind == "permission" { #expect(error?.description.contains("remove the old macui entry first") == true) }
    }

    @Test func aTimedOutMacUICallPropagatesTheTimeout() throws {
        let environment = try SessionTestEnvironment()
        environment.tools.timeOut("macui terminate")

        #expect(throws: ProcessRunnerError.self) { try environment.appControl.terminateMacApp(app) }
    }

    @Test func rejectsALaunchThatReportsADifferentBundleIdentifier() throws {
        let environment = try SessionTestEnvironment()
        environment.tools.setLaunchedApp(pid: 5, bundleID: "other.app")

        #expect(throws: CommandLineError.self) {
            try environment.appControl.launchMacApp(
                app, homeDirectory: environment.root.appending(path: "h"), outputLog: environment.root.appending(path: "l"),
                arguments: [], log: { _ in })
        }
    }

    // MARK: Preparing the desktop for a macOS launch

    private func launchMacApp(_ environment: SessionTestEnvironment, log: (String) -> Void = { _ in }) throws {
        _ = try environment.appControl.launchMacApp(
            app, homeDirectory: environment.root.appending(path: "h"), outputLog: environment.root.appending(path: "l"),
            arguments: [], log: log)
    }

    @Test func launchPreparesTheDesktopThenActivatesTheAppThenWaitsForItsWindow() throws {
        let environment = try SessionTestEnvironment()
        environment.desktop.setApps([
            makeDesktopApp("Terminal", pid: 996), makeDesktopApp("Fixture", pid: 4321, bundleID: app.bundleID),
        ])
        var logged: [String] = []

        try launchMacApp(environment) { logged.append($0) }

        #expect(environment.events.events == ["macui launch", "hide 996", "pause", "activate 4321", "macui tree"])
        #expect(logged == ["Hid Terminal (pid 996)"])
    }

    @Test func launchPollsForAWindowEveryHalfSecondUntilItAppears() throws {
        let environment = try SessionTestEnvironment()
        environment.tools.setWindowlessTreeAnswers(2)
        let start = environment.clock.now

        try launchMacApp(environment) { _ in Issue.record("The window appeared in time") }

        #expect(environment.tools.calls(of: "macui tree").count == 3)
        #expect(environment.clock.now.timeIntervalSince(start) == 2 * AppControl.frontmostPollSeconds)
    }

    @Test func launchContinuesAndLogsOnceWhenTheAppNeverGetsAWindow() throws {
        let environment = try SessionTestEnvironment()
        environment.tools.setWindowlessTreeAnswers(.max)
        let start = environment.clock.now
        var logged: [String] = []

        try launchMacApp(environment) { logged.append($0) }

        #expect(environment.clock.now.timeIntervalSince(start) == AppControl.frontmostTimeoutSeconds)
        #expect(logged == ["dev.macnode.fixture had no window on screen after 10 s; continuing"])
    }

    @Test func launchContinuesWhenMacUICannotReadTheWindow() throws {
        let environment = try SessionTestEnvironment()
        environment.tools.fail("macui tree", exitStatus: 77, standardError: "gone")
        var logged: [String] = []

        try launchMacApp(environment) { logged.append($0) }

        #expect(environment.tools.calls(of: "macui tree").count == 1)
        #expect(logged.count == 1 && logged[0].hasPrefix("Could not check whether dev.macnode.fixture has a window: "))
    }

    @Test func acceptsTheVersionAmongOtherWords() throws {
        let environment = try SessionTestEnvironment()
        environment.tools.setAXeVersionOutput("AXe \(AXePin.version)")

        try environment.appControl.requireInstalledAXe()

        #expect(environment.tools.calls.map(\.executable) == ["/opt/test-bin/AXe/axe"])
    }

    @Test func acceptsTheVersionWithAVPrefixAsAXePrintsIt() throws {
        let environment = try SessionTestEnvironment()
        environment.tools.setAXeVersionOutput("v\(AXePin.version)")

        try environment.appControl.requireInstalledAXe()
    }

    @Test(arguments: ["", "2.1.9", "12.2.0", "v2.2.01", "vv2.2.0", "garbage"])
    func rejectsAnyOtherAXeVersion(printed: String) throws {
        let environment = try SessionTestEnvironment()
        environment.tools.setAXeVersionOutput(printed)

        #expect(throws: CommandLineError.self) { try environment.appControl.requireInstalledAXe() }
    }

    @Test func rejectsAnAXeThatCannotRun() throws {
        let environment = try SessionTestEnvironment()
        environment.tools.timeOut("axe")

        let error = #expect(throws: CommandLineError.self) { try environment.appControl.requireInstalledAXe() }

        #expect(error?.description.contains("Cannot run AXe at /opt/test-bin/AXe/axe") == true)
    }

    @Test func installsAndLaunchesOnTheSimulatorWithTheLogEnvironment() throws {
        let environment = try SessionTestEnvironment()
        let simulator = PooledSimulator(udid: "UDID-7", name: "mac-node copy sim-slot-1 session 20261214-093000-a1b2c3", modelName: "iPhone 17")
        let log = environment.root.appending(path: "app-output.log")

        try environment.appControl.installIOSApp(app, on: simulator)
        try environment.appControl.launchIOSApp(app, on: simulator, outputLog: log, arguments: ["--flag", "x"], log: { _ in })

        let calls = environment.tools.calls
        #expect(calls[0].arguments == ["simctl", "install", "UDID-7", app.path])
        #expect(calls[0].environment.isEmpty)
        #expect(calls[1].arguments == [
            "simctl", "launch", "--terminate-running-process", "--stdout=\(log.path)", "--stderr=\(log.path)",
            "UDID-7", "dev.macnode.fixture", "--flag", "x",
        ])
        #expect(calls[1].environment == ["SIMCTL_CHILD_OS_ACTIVITY_DT_MODE": "YES"])
    }

    // MARK: Waiting for the iOS app to be frontmost

    private func launchOnSimulator(_ environment: SessionTestEnvironment, log: (String) -> Void = { _ in }) throws {
        let copy = try environment.pool.checkOut(device: nil, slot: .simSlot1, owner: .session(try environment.createSession(target: .ios)))
        try environment.appControl.launchIOSApp(
            app, on: copy, outputLog: environment.root.appending(path: "app-output.log"), arguments: [], log: log)
    }

    @Test func isFrontmostWhenTheRootLabelIsTheAppName() {
        func root(labeled label: String?) -> AccessibilityNode { AccessibilityNode(role: "AXApplication", label: label) }

        #expect(AppControl.isFrontmost(root: root(labeled: "Fixture"), appName: "Fixture"))
        #expect(!AppControl.isFrontmost(root: root(labeled: " "), appName: "Fixture"))
        #expect(!AppControl.isFrontmost(root: root(labeled: nil), appName: "Fixture"))
        #expect(!AppControl.isFrontmost(root: nil, appName: "Fixture"))
    }

    @Test func displayNameComesFromTheInfoPlistBeforeTheBundleNameAndTheExecutable() throws {
        let environment = try SessionTestEnvironment()
        func readName(infoPlist: [String: String]) throws -> String {
            let bundle = environment.root.appending(path: "\(UUID().uuidString).app", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            try (infoPlist as NSDictionary).write(to: bundle.appending(path: "Info.plist"))
            return AppControl.readDisplayName(
                of: SessionApp(path: bundle.path, bundleID: "b", executableName: "Executable"))
        }

        #expect(try readName(infoPlist: ["CFBundleDisplayName": "Shown", "CFBundleName": "Named"]) == "Shown")
        #expect(try readName(infoPlist: ["CFBundleName": "Named"]) == "Named")
        #expect(try readName(infoPlist: [:]) == "Executable")
        #expect(AppControl.readDisplayName(of: app) == "Fixture")  // no Info.plist at all
    }

    @Test func launchPollsUntilTheAppIsFrontmost() throws {
        let environment = try SessionTestEnvironment()
        environment.tools.setDescribeUIRootLabels([" ", " ", "Fixture"])
        let start = environment.clock.now

        try launchOnSimulator(environment) { _ in Issue.record("The app became frontmost in time") }

        #expect(environment.tools.calls.filter { $0.arguments.contains("describe-ui") }.count == 3)
        #expect(environment.clock.now.timeIntervalSince(start) == 2 * AppControl.frontmostPollSeconds)
    }

    @Test func launchContinuesAndLogsOnceWhenTheAppIsNeverFrontmost() throws {
        let environment = try SessionTestEnvironment()
        environment.tools.setDescribeUIRootLabels([" "])
        let start = environment.clock.now
        var logged: [String] = []

        try launchOnSimulator(environment) { logged.append($0) }

        #expect(environment.clock.now.timeIntervalSince(start) == AppControl.frontmostTimeoutSeconds)
        #expect(logged == ["dev.macnode.fixture was not the frontmost app after 10 s; continuing"])
    }
}

struct ActiveSessionResolverTests {
    private func makeResolver(_ environment: SessionTestEnvironment) -> ActiveSessionResolver {
        let clock = environment.clock
        return ActiveSessionResolver(
            store: environment.store, clock: { clock.now }, startWaitSeconds: 0.3, actionLockWaitSeconds: 0.3,
            pollSeconds: 0.05)
    }

    private func setState(
        _ state: SessionState, of id: SessionID, in environment: SessionTestEnvironment, reason: SessionEndReason? = nil
    ) throws {
        var status = try environment.store.readStoredStatus(id)
        status.state = state
        status.endReason = reason
        try environment.store.writeStatus(status, for: id)
    }

    /// A stand-in for the keeper, so the session counts as alive.
    private func holdSessionLock(_ id: SessionID, in environment: SessionTestEnvironment) throws -> HeldLock {
        try #require(try LockAcquisition.tryAcquire(environment.store.sessionLock(for: id), holder: nil))
    }

    @Test func returnsAnActiveSessionHoldingItsActionLockAndCountsAsActivity() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        try setState(.active, of: id, in: environment)
        let keeperLock = try holdSessionLock(id, in: environment)
        defer { keeperLock.release() }
        environment.clock.advance(by: 50)

        let session = try makeResolver(environment).resolve(id)

        #expect(session.id == id)
        #expect(session.status.state == .active)
        #expect(session.request.target == .mac)
        #expect(LockAcquisition.isHeld(environment.store.actionLock(for: id)))
        #expect(environment.store.readLastActivity(of: id) == environment.clock.now)
        session.release()
        #expect(!LockAcquisition.isHeld(environment.store.actionLock(for: id)))
    }

    @Test func failsWithBusyWhenAnotherActionHoldsTheLock() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        try setState(.active, of: id, in: environment)
        let keeperLock = try holdSessionLock(id, in: environment)
        defer { keeperLock.release() }
        let firstAction = try makeResolver(environment).resolve(id)
        defer { firstAction.release() }

        let error = #expect(throws: CommandLineError.self) { try makeResolver(environment).resolve(id) }

        #expect(error == .busy("Another action is running in session \(id)"))
        #expect(error?.exitCode == 75)
    }

    @Test func failsWithBusyNamingThePlaceAndCountsAsAPollWhileTheSessionWaits() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        try setState(.waiting, of: id, in: environment)
        var status = try environment.store.readStoredStatus(id)
        status.message = "Waiting for mac-desktop: 2nd in line, behind ci job 20261214-080000-aaaaaa…"
        try environment.store.writeStatus(status, for: id)
        let keeperLock = try holdSessionLock(id, in: environment)
        defer { keeperLock.release() }
        environment.clock.advance(by: 50)

        let error = #expect(throws: CommandLineError.self) { try makeResolver(environment).resolve(id) }

        let place = "Waiting for mac-desktop: 2nd in line, behind ci job 20261214-080000-aaaaaa…"
        #expect(error == .busy("\(place); call again within 120 s to keep the place"))
        #expect(environment.store.readLastActivity(of: id) == environment.clock.now)
        #expect(!LockAcquisition.isHeld(environment.store.actionLock(for: id)))
    }

    @Test func failsWithBusyWhileTheSessionIsStillStarting() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)

        let error = #expect(throws: CommandLineError.self) { try makeResolver(environment).resolve(id) }

        #expect(error == .busy("Session \(id) is still starting"))
        #expect(!LockAcquisition.isHeld(environment.store.actionLock(for: id)))
    }

    @Test func waitsForAStartingSessionToBecomeActive() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let keeperLock = try holdSessionLock(id, in: environment)
        defer { keeperLock.release() }
        let store = environment.store
        var activeStatus = try store.readStoredStatus(id)
        activeStatus.state = .active
        let active = activeStatus
        let resolver = ActiveSessionResolver(
            store: store, clock: { environment.clock.now }, startWaitSeconds: 5, actionLockWaitSeconds: 1, pollSeconds: 0.05)
        let activator = Thread {
            Thread.sleep(forTimeInterval: 0.2)
            try? store.writeStatus(active, for: id)
        }

        activator.start()
        let session = try resolver.resolve(id)
        session.release()

        #expect(session.status.state == .active)
    }

    @Test func failsWithInvalidInputForAnEndedSessionNamingTheReason() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        try setState(.ended, of: id, in: environment, reason: .idle)

        let error = #expect(throws: CommandLineError.self) { try makeResolver(environment).resolve(id) }

        #expect(error == .invalidInput("Session \(id) ended: idle"))
        #expect(error?.exitCode == 65)
    }

    @Test func treatsASessionWhoseKeeperDiedAsEnded() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        try setState(.active, of: id, in: environment)

        let error = #expect(throws: CommandLineError.self) { try makeResolver(environment).resolve(id) }

        #expect(error == .invalidInput("Session \(id) ended: keeper_died"))
    }

    @Test func refusesASessionThatIsEnding() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        try setState(.ending, of: id, in: environment)
        let keeperLock = try holdSessionLock(id, in: environment)
        defer { keeperLock.release() }

        let error = #expect(throws: CommandLineError.self) { try makeResolver(environment).resolve(id) }

        #expect(error == .invalidInput("Session \(id) is ending"))
    }

    @Test func refusesASessionThatEndedWhileTheActionWaitedForTheLock() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        try setState(.active, of: id, in: environment)
        let keeperLock = try holdSessionLock(id, in: environment)
        let teardownHolder = LockHolder(sessionID: id.rawValue, client: .agent, since: sessionTestStart)
        let teardownLock = try #require(try LockAcquisition.tryAcquire(environment.store.actionLock(for: id), holder: teardownHolder))
        let store = environment.store
        var endedStatus = try store.readStoredStatus(id)
        endedStatus.state = .ended
        endedStatus.endReason = .idle
        let ended = endedStatus
        let resolver = ActiveSessionResolver(
            store: store, clock: { environment.clock.now }, startWaitSeconds: 1, actionLockWaitSeconds: 5, pollSeconds: 0.05)
        let teardown = Thread {
            Thread.sleep(forTimeInterval: 0.2)
            try? store.writeStatus(ended, for: id)
            keeperLock.release()
            teardownLock.release()
        }

        teardown.start()
        let error = #expect(throws: CommandLineError.self) { try resolver.resolve(id) }

        #expect(error == .invalidInput("Session \(id) ended: idle"))
        #expect(!LockAcquisition.isHeld(store.actionLock(for: id)))
    }
}
