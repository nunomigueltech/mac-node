import Foundation
import LiveCopyCore
import Testing
import UICore
import XCDriverCore

@testable import MacRunCore

let sessionTestStart = Date(timeIntervalSince1970: 1_700_000_000)
let sessionTestRuntime = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
let sessionTestApp = SessionApp(path: "/Volumes/Build/mac-test/Fixture.app", bundleID: "dev.macnode.fixture", executableName: "Fixture")

/// A clock that moves only when a test or a fake sleep moves it.
final class FakeClock: @unchecked Sendable {
    private let stateLock = NSLock()
    private var current: Date

    init(_ start: Date = sessionTestStart) {
        current = start
    }

    var now: Date { stateLock.withLock { current } }

    func advance(by seconds: TimeInterval) {
        stateLock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

/// What happened in order, across fakes that record into the same log.
final class EventLog: @unchecked Sendable {
    private let stateLock = NSLock()
    private var recorded: [String] = []

    var events: [String] { stateLock.withLock { recorded } }

    func append(_ event: String) {
        stateLock.withLock { recorded.append(event) }
    }
}

/// A desktop that hides what it is told to hide, except the pids in `stubbornPIDs`. It never touches the real one.
final class FakeDesktop: @unchecked Sendable {
    private let stateLock = NSLock()
    private var apps: [DesktopApp]
    private var stubbornPIDs: Set<Int32> = []
    private var dialogs: [SystemDialog] = []
    private var unkillablePIDs: Set<Int32> = []
    private var footprints: [Int32: UInt64] = [:]
    private var windowCountReadings: [[String: Int]] = [[:]]
    private var windowlessAnswers = 0
    private var processes: [RunningProcess] = []
    private var unquittablePIDs: Set<Int32> = []
    private var launchArguments: [Int32: [String]] = [:]
    private var parentPIDs: [Int32: Int32] = [:]
    private var sessionIDs: [Int32: Int32] = [:]
    private var bootTime = Date.distantPast
    private var quitObserver: (@Sendable (Int32) -> Void)?
    private let eventLog: EventLog

    init(apps: [DesktopApp] = [], eventLog: EventLog) {
        self.apps = apps
        self.eventLog = eventLog
    }

    func setApps(_ newApps: [DesktopApp]) { stateLock.withLock { apps = newApps } }
    func setStubbornPIDs(_ pids: Set<Int32>) { stateLock.withLock { stubbornPIDs = pids } }
    func setProcesses(_ newProcesses: [RunningProcess], unquittablePIDs pids: Set<Int32> = []) {
        stateLock.withLock {
            processes = newProcesses
            unquittablePIDs = pids
        }
    }
    func setLaunchArguments(_ arguments: [Int32: [String]]) { stateLock.withLock { launchArguments = arguments } }
    func setParentPIDs(_ parentsByPID: [Int32: Int32]) { stateLock.withLock { parentPIDs = parentsByPID } }
    func setSessionIDs(_ sessionsByPID: [Int32: Int32]) { stateLock.withLock { sessionIDs = sessionsByPID } }
    func setBootTime(_ date: Date) { stateLock.withLock { bootTime = date } }
    /// `observer` runs when a process is asked to quit, before it leaves.
    func setQuitObserver(_ observer: @escaping @Sendable (Int32) -> Void) { stateLock.withLock { quitObserver = observer } }
    func setSystemDialogs(_ newDialogs: [SystemDialog]) { stateLock.withLock { dialogs = newDialogs } }
    func setUnkillablePIDs(_ pids: Set<Int32>) { stateLock.withLock { unkillablePIDs = pids } }
    func setFootprints(_ bytesByPID: [Int32: UInt64]) { stateLock.withLock { footprints = bytesByPID } }
    /// The next `count` checks for a window on screen answer no.
    func setWindowlessAnswers(_ count: Int) { stateLock.withLock { windowlessAnswers = count } }
    /// Each read returns the next reading; the last one is returned from then on.
    func setWindowCountReadings(_ readings: [[String: Int]]) { stateLock.withLock { windowCountReadings = readings } }

    var preparation: DesktopPreparation {
        DesktopPreparation(
            readApps: { self.stateLock.withLock { self.apps } },
            readSystemDialogs: { self.stateLock.withLock { self.dialogs } },
            hasOnScreenWindow: { pid in
                self.eventLog.append("window check \(pid)")
                return self.stateLock.withLock {
                    guard self.windowlessAnswers == 0 else {
                        self.windowlessAnswers -= 1
                        return false
                    }
                    return true
                }
            },
            readWindowCounts: {
                self.stateLock.withLock {
                    self.windowCountReadings.count > 1 ? self.windowCountReadings.removeFirst() : self.windowCountReadings[0]
                }
            },
            hideApp: { pid in
                self.eventLog.append("hide \(pid)")
                self.stateLock.withLock {
                    guard !self.stubbornPIDs.contains(pid), let index = self.apps.firstIndex(where: { $0.pid == pid }) else { return }
                    let app = self.apps[index]
                    self.apps[index] = DesktopApp(
                        name: app.name, pid: app.pid, bundleID: app.bundleID, isRegular: app.isRegular, isHidden: true,
                        hasOnScreenWindow: app.hasOnScreenWindow)
                }
            },
            isAppHidden: { pid in
                self.stateLock.withLock { self.apps.first { $0.pid == pid }?.isHidden ?? true }
            },
            activateApp: { self.eventLog.append("activate \($0)") },
            pause: { _ in self.eventLog.append("pause") },
            readProcesses: { self.stateLock.withLock { self.processes } },
            readLaunchArguments: { pid in self.stateLock.withLock { self.launchArguments[pid] ?? [] } },
            requestQuit: { pid in
                self.eventLog.append("quit \(pid)")
                self.stateLock.withLock { self.quitObserver }?(pid)
                self.stateLock.withLock {
                    if !self.unquittablePIDs.contains(pid) { self.processes.removeAll { $0.pid == pid } }
                }
            },
            forceQuit: { pid in
                self.eventLog.append("force \(pid)")
                self.stateLock.withLock {
                    if !self.unkillablePIDs.contains(pid) { self.processes.removeAll { $0.pid == pid } }
                }
            },
            isProcessRunning: { pid in self.stateLock.withLock { self.processes.contains { $0.pid == pid } } },
            readFootprintBytes: { pid in self.stateLock.withLock { self.footprints[pid] } },
            readParentPID: { pid in self.stateLock.withLock { self.parentPIDs[pid] } },
            readSessionID: { pid in self.stateLock.withLock { self.sessionIDs[pid] } },
            readBootTime: { self.stateLock.withLock { self.bootTime } })
    }
}

func makeDesktopApp(
    _ name: String, pid: Int32, bundleID: String? = nil, isRegular: Bool = true, isHidden: Bool = false,
    hasOnScreenWindow: Bool = true
) -> DesktopApp {
    DesktopApp(
        name: name, pid: pid, bundleID: bundleID ?? "test.\(name)", isRegular: isRegular, isHidden: isHidden,
        hasOnScreenWindow: hasOnScreenWindow)
}

func makePrivacyDialog() -> SystemDialog {
    SystemDialog(ownerName: "UserNotificationCenter", frame: Frame(x: 100, y: 200, width: 400, height: 300))
}

struct RecordedToolCall: Equatable {
    let executable: String
    let arguments: [String]
    let timeoutSeconds: TimeInterval?
    let environment: [String: String]
}

private struct FakeSimulatorCopy {
    let udid: String
    let name: String
    var state: String
    let dataPath: String
}

/// Answers `macui`, `axe` and `xcrun simctl` the way a healthy Mac would, unless a test scripts a failure.
/// Every call is recorded.
final class FakeSessionTools: ToolRunning, @unchecked Sendable {
    private let stateLock = NSLock()
    private var recordedCalls: [RecordedToolCall] = []
    private var copies: [FakeSimulatorCopy] = []
    private var nextUDIDNumber = 1
    private let dataDirectory: URL
    private var scriptedFailures: [String: ProcessOutput] = [:]
    private var scriptedTimeouts: Set<String> = []
    private var launchedPID: Int32 = 4321
    private var launchedBundleID: String?
    private var axeVersionOutput = AXePin.version
    private var macUIPermissionsOutput = #"{"accessibility":true,"screen_recording":true,"responsibility":"disclaimed"}"#
    private var scriptedRootLabels: [String] = []
    private var eventLog: EventLog?
    private var xcodebuildBehavior = XcodebuildBehavior.runsUntilStopped
    private var xcodebuildTestRuns: [Data] = []
    private var hasXcodebuildSeenStopFile = false

    init(dataDirectory: URL) {
        self.dataDirectory = dataDirectory
        _ = addGolden()
    }

    var calls: [RecordedToolCall] { stateLock.withLock { recordedCalls } }
    var copyNames: [String] { stateLock.withLock { copies.map(\.name).filter { $0.hasPrefix("mac-node copy") } } }

    /// Calls whose first argument is `name`, for `macui`; the simctl subcommand for `xcrun simctl`.
    func calls(of name: String) -> [RecordedToolCall] {
        calls.filter { Self.key(of: $0.executable, $0.arguments) == name }
    }

    /// The arguments after `simctl` of every simctl call.
    var simctlCalls: [[String]] {
        calls.filter { $0.arguments.first == "simctl" }.map { Array($0.arguments.dropFirst()) }
    }

    func fail(_ key: String, exitStatus: Int32, standardError: String) {
        stateLock.withLock {
            scriptedFailures[key] = ProcessOutput(
                exitStatus: exitStatus, standardOutput: Data(), standardError: Data(standardError.utf8))
        }
    }

    func timeOut(_ key: String) {
        _ = stateLock.withLock { scriptedTimeouts.insert(key) }
    }

    func setAXeVersionOutput(_ output: String) {
        stateLock.withLock { axeVersionOutput = output }
    }

    func setMacUIGrants(accessibility: Bool, screenRecording: Bool) {
        stateLock.withLock {
            macUIPermissionsOutput =
                #"{"accessibility":\#(accessibility),"screen_recording":\#(screenRecording),"responsibility":"disclaimed"}"#
        }
    }

    /// The root labels that successive `describe-ui` calls report; the last one repeats. The default is the
    /// label of the app under test, so a launch finds it frontmost at once.
    func setDescribeUIRootLabels(_ labels: [String]) {
        stateLock.withLock { scriptedRootLabels = labels }
    }

    func record(into log: EventLog) {
        stateLock.withLock { eventLog = log }
    }

    func setLaunchedApp(pid: Int32, bundleID: String) {
        stateLock.withLock {
            launchedPID = pid
            launchedBundleID = bundleID
        }
    }

    func run(
        _ executablePath: String, _ arguments: [String], currentDirectory: URL?, timeoutSeconds: TimeInterval?,
        additionalEnvironment: [String: String]
    ) throws -> ProcessOutput {
        let key = Self.key(of: executablePath, arguments)
        let isTimedOut = stateLock.withLock {
            eventLog?.append(key)
            recordedCalls.append(
                RecordedToolCall(
                    executable: executablePath, arguments: arguments, timeoutSeconds: timeoutSeconds,
                    environment: additionalEnvironment))
            return scriptedTimeouts.contains(key)
        }
        if isTimedOut {
            throw ProcessRunnerError.timedOut(
                executablePath: executablePath, arguments: arguments, seconds: timeoutSeconds ?? 0)
        }
        if let failure = stateLock.withLock({ scriptedFailures[key] }) { return failure }
        return stateLock.withLock { answer(executablePath, arguments) }
    }

    /// What the `xcodebuild` that hosts the XCTest driver does.
    enum XcodebuildBehavior {
        /// Runs until the `stop` file appears beside its `.xctestrun`, as the driver's test does.
        case runsUntilStopped
        /// Prints `output` and exits with `status` at once.
        case exits(status: Int32, output: String)
    }

    /// The `.xctestrun` that each `xcodebuild` started with, read when it started.
    var testRunsOfXcodebuild: [Data] { stateLock.withLock { xcodebuildTestRuns } }
    var didXcodebuildEndOnTheStopFile: Bool { stateLock.withLock { hasXcodebuildSeenStopFile } }

    func setXcodebuildBehavior(_ behavior: XcodebuildBehavior) {
        stateLock.withLock { xcodebuildBehavior = behavior }
    }

    /// Only the driver's `xcodebuild` is started this way; it reports no pid, so nothing can signal it.
    func runAppendingOutput(
        _ executablePath: String, _ arguments: [String], currentDirectory: URL?, logFile: URL,
        timeoutSeconds: TimeInterval?,
        additionalEnvironment: [String: String], onLaunch: (@Sendable (Int32) -> Void)?
    ) throws -> Int32 {
        guard URL(filePath: executablePath).lastPathComponent == "xcodebuild" else {
            Issue.record("A session appended the output of \(executablePath) to a log")
            return 0
        }
        let behavior = stateLock.withLock {
            recordedCalls.append(
                RecordedToolCall(
                    executable: executablePath, arguments: arguments, timeoutSeconds: nil,
                    environment: additionalEnvironment))
            eventLog?.append("xcodebuild")
            return xcodebuildBehavior
        }
        switch behavior {
        case .exits(let status, let output):
            try Data(output.utf8).write(to: logFile)
            return status
        case .runsUntilStopped:
            try Data("Test Suite 'XCDriverSession' started\n".utf8).write(to: logFile)
            let testRun = try #require(arguments.drop { $0 != "-xctestrun" }.dropFirst().first)
            // The test run is in the products folder, which is in the driver's folder.
            let stopFile = URL(filePath: testRun).deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: DriverWire.stopFileName)
            let testRunContents = try Data(contentsOf: URL(filePath: testRun))
            stateLock.withLock { xcodebuildTestRuns.append(testRunContents) }
            let deadline = Date().addingTimeInterval(30)
            while !FileManager.default.fileExists(atPath: stopFile.path), Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            stateLock.withLock { hasXcodebuildSeenStopFile = FileManager.default.fileExists(atPath: stopFile.path) }
            return 0
        }
    }

    /// `macui <command>` is keyed by its command, `axe` by "axe", `xcrun simctl <command>` by "simctl <command>".
    private static func key(of executablePath: String, _ arguments: [String]) -> String {
        switch URL(filePath: executablePath).lastPathComponent {
        case "macui": return arguments.first.map { "macui \($0)" } ?? "macui"
        case "axe": return "axe"
        default: return arguments.first == "simctl" ? "simctl \(arguments.dropFirst().first ?? "")" : executablePath
        }
    }

    private func answer(_ executablePath: String, _ arguments: [String]) -> ProcessOutput {
        switch URL(filePath: executablePath).lastPathComponent {
        case "macui": return answerMacUI(arguments)
        case "axe" where arguments.contains("describe-ui"): return answerDescribeUI()
        case "axe": return success(axeVersionOutput + "\n")
        case "rsync":
            // Like rsync, it leaves the destination folder behind (the last argument).
            if let destination = arguments.last {
                try? FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
            }
            return success("")
        default: return answerSimctl(Array(arguments.dropFirst()))
        }
    }

    private func answerDescribeUI() -> ProcessOutput {
        let label = scriptedRootLabels.count > 1 ? scriptedRootLabels.removeFirst() : (scriptedRootLabels.first ?? sessionTestApp.executableName)
        let root = #"{"type":"Application","AXLabel":"\#(label)","frame":{"x":0,"y":0,"width":402,"height":874},"children":[]}"#
        return success(#"{"didError":false,"data":{"result":[\#(root)]}}"#)
    }

    private func answerMacUI(_ arguments: [String]) -> ProcessOutput {
        if arguments.first == "permissions" { return success(macUIPermissionsOutput) }
        if arguments.first == "tree" {
            return success(#"{"action":"tree","window":{"x":0,"y":0,"width":400,"height":300},"tree":[]}"#)
        }
        guard arguments.first == "launch" else { return success("{}") }
        let bundleID = launchedBundleID ?? sessionTestApp.bundleID
        return success("{\"pid\":\(launchedPID),\"bundle_id\":\"\(bundleID)\"}")
    }

    private func answerSimctl(_ subcommand: [String]) -> ProcessOutput {
        switch subcommand[0] {
        case "list" where subcommand[1] == "devices": return success(devicesJSON())
        case "list": return success(runtimesJSON)
        case "clone":
            let udid = makeCopy(named: subcommand[2])
            return success(udid)
        case "bootstatus": setState("Booted", of: subcommand[1])
        case "shutdown": setState("Shutdown", of: subcommand[1])
        case "delete": copies.removeAll { $0.udid == subcommand[1] }
        default: break  // install, launch, erase and the like succeed without output
        }
        return success("")
    }

    private func addGolden() -> String {
        stateLock.withLock { makeCopy(named: "mac-node golden iPhone 17") }
    }

    private func makeCopy(named name: String) -> String {
        let udid = "UDID-\(nextUDIDNumber)"
        nextUDIDNumber += 1
        copies.append(
            FakeSimulatorCopy(udid: udid, name: name, state: "Shutdown", dataPath: dataDirectory.appending(path: udid).path))
        return udid
    }

    private func setState(_ state: String, of udid: String) {
        if let index = copies.firstIndex(where: { $0.udid == udid }) { copies[index].state = state }
    }

    private func devicesJSON() -> String {
        let entries = copies.map {
            "{\"udid\":\"\($0.udid)\",\"name\":\"\($0.name)\",\"state\":\"\($0.state)\",\"isAvailable\":true,\"dataPath\":\"\($0.dataPath)\"}"
        }
        return "{\"devices\":{\"\(sessionTestRuntime)\":[\(entries.joined(separator: ","))]}}"
    }

    private var runtimesJSON: String {
        """
        {"runtimes":[{"identifier":"\(sessionTestRuntime)","isAvailable":true,"supportedDeviceTypes":[
        {"name":"iPhone 17","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17"}]}]}
        """
    }

    private func success(_ output: String) -> ProcessOutput {
        ProcessOutput(exitStatus: 0, standardOutput: Data(output.utf8), standardError: Data())
    }
}

/// A temporary mac-test root with fake tools and a fake clock, and everything a keeper test needs.
final class SessionTestEnvironment: @unchecked Sendable {
    let root: URL
    let paths: MacTestPaths
    /// A fake path, unless the test installs the XCTest driver, which needs a real folder.
    let executableDirectory: URL
    let tools: FakeSessionTools
    let clock = FakeClock()
    let poolConfiguration: SimulatorPoolConfiguration
    let events = EventLog()
    let desktop: FakeDesktop
    let liveCopies = FakeLiveCopies()

    var store: SessionStore { SessionStore(paths: paths) }
    var locks: LockTable { LockTable(paths: paths) }

    init(installsXCTestDriver: Bool = false) throws {
        root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        paths = makeTestPaths(root: root)
        if installsXCTestDriver {
            executableDirectory = root.appending(path: "bin", directoryHint: .isDirectory)
            let driverDirectory = executableDirectory.appending(path: "xcdriver", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: driverDirectory, withIntermediateDirectories: true)
            try recordedXCTestRunTemplate.write(to: driverDirectory.appending(path: XCTestRunFile.fileName))
        } else {
            executableDirectory = URL(filePath: "/opt/test-bin", directoryHint: .isDirectory)
        }
        let allowedRoot = root.appending(path: "sims", directoryHint: .isDirectory)
        let deviceSet = allowedRoot.appending(path: "Devices", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: deviceSet, withIntermediateDirectories: true)
        tools = FakeSessionTools(dataDirectory: deviceSet)
        tools.record(into: events)
        desktop = FakeDesktop(eventLog: events)
        poolConfiguration = SimulatorPoolConfiguration(
            allowedRoot: allowedRoot, deviceSetDirectory: deviceSet, passesSetArgument: false,
            goldens: SimulatorPoolConfiguration.production.goldens, commandTimeoutSeconds: 11, bootTimeoutSeconds: 22)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var pool: SimulatorPool {
        SimulatorPool(
            configuration: poolConfiguration, tools: tools, log: { _ in }, isOwnerAlive: { [paths] in $0.isAlive(in: paths) })
    }

    var appControl: AppControl {
        let clock = clock
        return AppControl(
            tools: tools, executableDirectory: executableDirectory, simulatorPool: pool, desktop: desktop.preparation, now: { clock.now },
            pause: { clock.advance(by: $0) })
    }

    /// `onSleep` runs after the fake clock moved on, once per second of the keeper's loop.
    func makeKeeper(
        isTerminationRequested: @escaping @Sendable () -> Bool = { false },
        actionLockWaitSeconds: TimeInterval = 0.2,
        onSleep: @escaping @Sendable () -> Void = {},
        onTimeRead: @escaping @Sendable () -> Void = {}
    ) -> SessionKeeper {
        let clock = clock
        return SessionKeeper(
            paths: paths,
            now: {
                onTimeRead()
                return clock.now
            },
            sleep: { seconds in
                clock.advance(by: seconds)
                onSleep()
            },
            isTerminationRequested: isTerminationRequested, appControl: appControl, simulatorPool: pool,
            liveCopies: liveCopies,
            actionLockWaitSeconds: actionLockWaitSeconds)
    }

    func createSession(
        target: SessionTarget, device: String? = nil, driver: SessionDriver = .macui, client: ClientKind = .agent,
        app: SessionApp = sessionTestApp, fixture: String? = nil, isKeyboardNavigationOn: Bool? = nil
    ) throws -> SessionID {
        let request = SessionRequest(
            target: target, appJobID: "20261214-093000-a1b2c3", device: device,
            driver: target == .mac ? driver : nil, fixture: fixture, isKeyboardNavigationOn: isKeyboardNavigationOn,
            client: client, submittedAt: clock.now)
        return try store.create(request, app: app, now: clock.now)
    }

    func holdResource(_ resource: Resource, as holder: LockHolder) throws -> HeldLock {
        try #require(try LockAcquisition.tryAcquire(locks.lock(for: resource), holder: holder))
    }
}

extension SessionTestEnvironment {
    var jobs: JobStore { JobStore(paths: paths) }

    /// A job as its runner leaves it while it waits for locks; the returned lock is the live runner.
    func addWaitingJob(
        _ rawJobID: String, client: ClientKind = .agent, submittedAt: Date = sessionTestStart, waitingFor: [String]
    ) throws -> HeldLock {
        let id = try #require(JobID(validating: rawJobID))
        let request = JobRequest(
            workspaceID: "0123456789abcdef", action: .test, platform: .macos, kind: .unit, subdir: nil,
            workspaceFile: nil, project: nil, scheme: nil, device: nil, only: [], includePerformance: false,
            client: client, lockWaitSeconds: 600, submittedAt: submittedAt)
        try FileManager.default.createDirectory(at: jobs.files(for: id).directory, withIntermediateDirectories: true)
        try ContractJSON.write(request, to: jobs.files(for: id).request)
        try jobs.writeStatus(
            JobStatus(state: .waitingForLock, message: "Waiting", updatedAt: submittedAt, waitingFor: waitingFor), for: id)
        return try #require(try LockAcquisition.tryAcquire(jobs.runnerLock(for: id), holder: nil))
    }

    func finishJob(_ rawJobID: String) throws {
        let id = try #require(JobID(validating: rawJobID))
        try jobs.writeStatus(
            JobStatus(state: .finished, message: "Done", updatedAt: sessionTestStart, outcome: .passed, exitCode: 0),
            for: id)
    }

    /// A session as its keeper leaves it while it waits for locks; the returned lock is the live keeper.
    func addWaitingSession(
        _ rawSessionID: String, client: ClientKind = .agent, submittedAt: Date = sessionTestStart,
        waitingFor: [String]
    ) throws -> HeldLock {
        let id = try #require(SessionID(validating: rawSessionID))
        let request = SessionRequest(
            target: .mac, appJobID: "20261214-093000-a1b2c3", device: nil, client: client, submittedAt: submittedAt)
        try FileManager.default.createDirectory(at: store.files(for: id).directory, withIntermediateDirectories: true)
        try ContractJSON.write(request, to: store.files(for: id).request)
        try store.writeStatus(
            SessionStatus(
                state: .waiting, message: "Waiting", updatedAt: submittedAt, startedAt: submittedAt, target: .mac,
                app: sessionTestApp, waitingFor: waitingFor),
            for: id)
        return try #require(try LockAcquisition.tryAcquire(store.sessionLock(for: id), holder: nil))
    }
}

/// Stands in for the hidden copies: nothing is signed or started.
final class FakeLiveCopies: LiveCopyHosting, @unchecked Sendable {
    final class Copy: LiveCopyProcess {
        let processID: Int32
        let openDatabases: [String]
        var exit: String?
        private(set) var isStopped = false
        private(set) var isQuit = false
        var onQuit: () -> Void = {}
        private(set) var wasQuitAbandoned = false

        init(processID: Int32, openDatabases: [String]) {
            self.processID = processID
            self.openDatabases = openDatabases
        }

        func findExit() -> String? { exit }

        func stop(log: (String) -> Void) { isStopped = true }

        func quit(log: (String) -> Void, isAbandoned: () -> Bool) -> Bool {
            isQuit = true
            onQuit()
            wasQuitAbandoned = isAbandoned()
            return wasQuitAbandoned
        }
    }

    /// The database each copy opens, from the number of the launch and the launch's arguments.
    var openDatabases: @Sendable (Int, [String]) -> [String] = { number, _ in ["/copy/tmp/run-\(number)/carrel.sqlite"] }
    /// Why the launch with this number fails, if it does.
    var launchFailure: @Sendable (Int) -> String? = { _ in nil }
    var onLaunch: @Sendable (Int) -> Void = { _ in }
    var onQuit: @Sendable () -> Void = {}
    /// Why the keyboard navigation proof fails, if it does.
    var keyboardNavigationFailure: String?
    /// Whether a pass is recorded already, so that no proof runs.
    var isKeyboardNavigationProven = false
    var onKeyboardNavigationProof: @Sendable () -> Void = {}
    /// For each keyboard navigation proof, whether it was the one of the session's first start.
    private(set) var keyboardNavigationProofs: [Bool] = []
    private(set) var launches: [LiveCopySettings] = []
    private(set) var preparedBundleIDs: [String] = []
    private(set) var startedCopies: [Copy] = []

    func requireInstalledHarness(for app: SessionApp) throws {}

    func prepare(_ app: SessionApp, bundleID: String) throws -> SessionApp {
        preparedBundleIDs.append(bundleID)
        var prepared = app
        prepared.bundleID = bundleID
        return prepared
    }

    /// What the proofs find.
    var proofOutcome = ProofOutcome()
    var recordedPasses = 0

    func recordPassedRelease() throws {
        recordedPasses += 1
    }

    func prove(_ app: SessionApp, files: SessionFiles, fixture: String?, log: (String) -> Void) throws -> ProofOutcome {
        proofOutcome
    }

    func proveKeyboardNavigation(
        _ app: SessionApp, files: SessionFiles, fixture: String?, isFirstStart: Bool, log: (String) -> Void,
        isAbandoned: () -> Bool
    ) throws -> Bool {
        guard !isKeyboardNavigationProven else { return false }
        keyboardNavigationProofs.append(isFirstStart)
        onKeyboardNavigationProof()
        if isAbandoned() { throw LiveCopyError("The keyboard navigation check was ended early") }
        if let keyboardNavigationFailure { throw LiveCopyError(keyboardNavigationFailure) }
        return true
    }

    func launch(
        _ app: SessionApp, files: SessionFiles, settings: LiveCopySettings, log: (String) -> Void,
        isAbandoned: () -> Bool
    ) throws -> any LiveCopyProcess {
        launches.append(settings)
        let number = launches.count
        onLaunch(number)
        if let failure = launchFailure(number) { throw LiveCopyError(failure) }
        if isAbandoned() { throw LiveCopyError("The wait for the hidden copy was given up") }
        let copy = Copy(processID: Int32(4241 + number), openDatabases: openDatabases(number, settings.arguments))
        copy.onQuit = onQuit
        startedCopies.append(copy)
        return copy
    }
}
