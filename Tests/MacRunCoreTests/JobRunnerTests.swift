import Foundation
import Testing
import UICore

@testable import MacRunCore

private struct FakeSimulatorCopy: Equatable {
    let udid: String
    let name: String
    var state: String
}

private struct ToolCall {
    let executable: String
    let arguments: [String]
    let environment: [String: String]
    var timeoutSeconds: TimeInterval?
}

/// Answers every tool call the runner makes with a plausible success unless the test overrides it.
private final class FakeTools: ToolRunning, @unchecked Sendable {
    typealias AppendBehavior = @Sendable (_ arguments: [String]) -> Int32

    private let stateLock = NSLock()
    private var recordedCalls: [ToolCall] = []
    private let schemes: [String]
    private let appendBehavior: AppendBehavior
    private let simulatorDataDirectory: URL
    private var simulatorCopies: [FakeSimulatorCopy] = []
    private var nextCopyNumber = 1
    private var simctlSubcommandThatTimesOut: String?
    private var failingSimctl: (subcommand: String, beforeFailing: () -> Void)?
    private var rsyncError: String?
    private var testResultsByBundleName: [String: (summary: String, tests: String)] = [:]
    private var outputOfNextTestRuns: [[String]] = []
    private var testRunCount = 0
    private var enumeratedTests: [String]?
    private var enumerationAction: (() -> Void)?
    private var numberOfTestRunThatThrows: Int?
    private var isPackageTestRunTimingOut = false
    private var isCompileTimingOut = false

    init(schemes: [String], simulatorDataDirectory: URL, appendBehavior: @escaping AppendBehavior) {
        self.schemes = schemes
        self.simulatorDataDirectory = simulatorDataDirectory
        self.appendBehavior = appendBehavior
    }

    /// The copies cloned from the golden and not yet deleted.
    var remainingCopies: [FakeSimulatorCopy] { stateLock.withLock { simulatorCopies } }

    var simctlSubcommands: [[String]] { calls.filter { $0.arguments.first == "simctl" }.map { Array($0.arguments.dropFirst()) } }

    func makeSimctlTimeOut(subcommand: String) {
        stateLock.withLock { simctlSubcommandThatTimesOut = subcommand }
    }

    /// Answers `xcresulttool` for the bundle with these documents instead of three passing tests.
    func stubTestResults(bundleName: String, summary: String, tests: String) {
        stateLock.withLock { testResultsByBundleName[bundleName] = (summary, tests) }
    }

    /// Makes the test enumeration list these tests instead of the default two.
    func stubEnumeratedTests(_ identifiers: [String]) {
        stateLock.withLock { enumeratedTests = identifiers }
    }

    /// Runs `action` while the tests are enumerated.
    func runDuringEnumeration(_ action: @escaping () -> Void) {
        stateLock.withLock { enumerationAction = action }
    }

    /// Makes the `number`th `test-without-building` run fail to start.
    func makeTestRunThrow(number: Int) {
        stateLock.withLock { numberOfTestRunThatThrows = number }
    }

    /// Makes each `test-without-building` run print the lines of the next entry to the job log.
    func printInNextTestRuns(_ lineGroups: [[String]]) {
        stateLock.withLock { outputOfNextTestRuns = lineGroups }
    }

    func makeRsyncFail(withError text: String) {
        stateLock.withLock { rsyncError = text }
    }

    /// Makes every call of `subcommand` exit with status 1 after running `beforeFailing`.
    func makeSimctlFail(subcommand: String, beforeFailing: @escaping () -> Void) {
        stateLock.withLock { failingSimctl = (subcommand, beforeFailing) }
    }

    /// Makes `swift test` run past its time limit.
    func makePackageTestRunTimeOut() {
        stateLock.withLock { isPackageTestRunTimingOut = true }
    }

    /// Makes each compile run past its time limit, if it was given one.
    func makeCompileTimeOut() {
        stateLock.withLock { isCompileTimingOut = true }
    }

    var calls: [ToolCall] { stateLock.withLock { recordedCalls } }

    func calls(startingWith firstArgument: String) -> [ToolCall] {
        calls.filter { $0.arguments.first == firstArgument }
    }

    func run(
        _ executablePath: String,
        _ arguments: [String],
        currentDirectory: URL?,
        timeoutSeconds: TimeInterval?,
        additionalEnvironment: [String: String]
    ) throws -> ProcessOutput {
        record(executablePath, arguments, environment: additionalEnvironment)
        if executablePath.hasSuffix("/rsync") { copyTestRuns(arguments) }
        if executablePath.hasSuffix("/rsync"), let error = stateLock.withLock({ rsyncError }) {
            return ProcessOutput(exitStatus: 23, standardOutput: Data(), standardError: Data(error.utf8))
        }
        if arguments.first == "simctl" {
            let simctlArguments = Array(arguments.dropFirst())
            if stateLock.withLock({ simctlSubcommandThatTimesOut }) == simctlArguments.first {
                throw ProcessRunnerError.timedOut(
                    executablePath: executablePath, arguments: arguments, seconds: timeoutSeconds ?? 0)
            }
            if let failing = stateLock.withLock({ failingSimctl }), failing.subcommand == simctlArguments.first {
                failing.beforeFailing()
                return ProcessOutput(exitStatus: 1, standardOutput: Data(), standardError: Data("killed".utf8))
            }
            return ProcessOutput(
                exitStatus: 0, standardOutput: Data(answerSimctl(simctlArguments).utf8), standardError: Data())
        }
        return ProcessOutput(exitStatus: 0, standardOutput: Data(answer(to: arguments).utf8), standardError: Data())
    }

    func runAppendingOutput(
        _ executablePath: String,
        _ arguments: [String],
        currentDirectory: URL?,
        logFile: URL,
        timeoutSeconds: TimeInterval?,
        additionalEnvironment: [String: String],
        onLaunch: (@Sendable (Int32) -> Void)?
    ) throws -> Int32 {
        record(executablePath, arguments, environment: additionalEnvironment, timeoutSeconds: timeoutSeconds)
        if arguments.contains("-enumerate-tests") {
            writeEnumeration(to: argument(after: "-test-enumeration-output-path", in: arguments))
            stateLock.withLock { enumerationAction }?()
            return 0
        }
        if arguments.first == "test-without-building" {
            for line in takeOutputOfNextTestRun() { try LogFile.appendLine(line, to: logFile) }
            if isTestRunThatThrows() { throw ProcessRunnerError.timedOut(executablePath: executablePath, arguments: arguments, seconds: 1) }
        }
        let exitStatus = appendBehavior(arguments)
        if isPackageTestRun(arguments) && stateLock.withLock({ isPackageTestRunTimingOut }) {
            throw ProcessRunnerError.timedOut(executablePath: executablePath, arguments: arguments, seconds: timeoutSeconds ?? 0)
        }
        if let timeoutSeconds, isCompile(arguments), stateLock.withLock({ isCompileTimingOut }) {
            throw ProcessRunnerError.timedOut(executablePath: executablePath, arguments: arguments, seconds: timeoutSeconds)
        }
        return exitStatus
    }

    private func isCompile(_ arguments: [String]) -> Bool {
        arguments.first == "build" || arguments.first == "build-for-testing" || arguments.starts(with: ["swift", "build"])
    }

    private func isTestRunThatThrows() -> Bool {
        stateLock.withLock {
            testRunCount += 1
            return testRunCount == numberOfTestRunThatThrows
        }
    }

    private func takeOutputOfNextTestRun() -> [String] {
        stateLock.withLock { outputOfNextTestRuns.isEmpty ? [] : outputOfNextTestRuns.removeFirst() }
    }

    private func record(
        _ executable: String, _ arguments: [String], environment: [String: String], timeoutSeconds: TimeInterval? = nil
    ) {
        stateLock.withLock {
            recordedCalls.append(
                ToolCall(
                    executable: executable, arguments: arguments, environment: environment, timeoutSeconds: timeoutSeconds))
        }
    }

    /// Like the staging rsync, leaves the included `.xctestrun` in the destination (the last two arguments are
    /// the source and the destination).
    private func copyTestRuns(_ arguments: [String]) {
        let folders = arguments.suffix(2)
        for include in arguments where include.hasSuffix(".xctestrun") {
            let name = include.replacingOccurrences(of: "--include=/", with: "")
            try? FileManager.default.copyItem(atPath: folders.first! + name, toPath: folders.last! + name)
        }
    }

    private func answer(to arguments: [String]) -> String {
        if arguments.contains("-list") {
            let quotedSchemes = schemes.map { "\"\($0)\"" }.joined(separator: ",")
            return "{\"project\":{\"schemes\":[\(quotedSchemes)]}}"
        }
        if arguments.starts(with: ["xcresulttool", "export"]) {
            write("[]", toPathAfter: "--output-path", in: arguments, fileName: "manifest.json")
            return ""
        }
        if arguments.starts(with: ["xcresulttool", "get", "build-results"]) {
            return "{\"errors\":[{\"message\":\"boom\",\"sourceURL\":\"file:///a/B.swift#StartingLineNumber=3\"}]}"
        }
        let stubbedResults = stateLock.withLock {
            testResultsByBundleName[URL(filePath: argument(after: "--path", in: arguments)).lastPathComponent]
        }
        if arguments.starts(with: ["xcresulttool", "get", "test-results", "summary"]) {
            if let stubbedResults { return stubbedResults.summary }
            return "{\"totalTestCount\":3,\"passedTests\":3,\"failedTests\":0,\"skippedTests\":0,\"expectedFailures\":0}"
        }
        if arguments.starts(with: ["xcresulttool", "get", "test-results", "tests"]) {
            if let stubbedResults { return stubbedResults.tests }
            return "{\"testNodes\":[]}"
        }
        return ""
    }

    private func answerSimctl(_ arguments: [String]) -> String {
        stateLock.withLock {
            switch arguments[0] {
            case "list" where arguments[1] == "devices": return simulatorListing()
            case "list": return runtimeListing
            case "clone":
                let udid = "COPY-\(nextCopyNumber)"
                nextCopyNumber += 1
                simulatorCopies.append(FakeSimulatorCopy(udid: udid, name: arguments[2], state: "Shutdown"))
                return udid
            case "bootstatus": setState("Booted", ofCopy: arguments[1])
            case "shutdown": setState("Shutdown", ofCopy: arguments[1])
            case "delete": simulatorCopies.removeAll { $0.udid == arguments[1] }
            default: Issue.record("Unexpected simctl subcommand \(arguments)")
            }
            return ""
        }
    }

    private func setState(_ state: String, ofCopy udid: String) {
        guard let index = simulatorCopies.firstIndex(where: { $0.udid == udid }) else { return }
        simulatorCopies[index].state = state
    }

    private func simulatorListing() -> String {
        let devices = [FakeSimulatorCopy(udid: "GOLDEN-1", name: "mac-node golden iPhone 17", state: "Shutdown")]
            + simulatorCopies
        let entries = devices.map {
            """
            {"udid":"\($0.udid)","name":"\($0.name)","state":"\($0.state)","isAvailable":true,\
            "dataPath":"\(simulatorDataDirectory.appending(path: $0.udid).path)"}
            """
        }
        return "{\"devices\":{\"com.apple.CoreSimulator.SimRuntime.iOS-27-2\":[\(entries.joined(separator: ","))]}}"
    }

    private let runtimeListing = """
        {"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2","isAvailable":true,
        "supportedDeviceTypes":[{"name":"iPhone 17","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17"}]}]}
        """

    private func writeEnumeration(to path: String) {
        let identifiers = stateLock.withLock { enumeratedTests }
            ?? ["UITests/UITests/testLaunchPerformance()", "UITests/UITests/testIncrement()"]
        let tests = identifiers.map { "{\"identifier\":\"\($0)\"}" }.joined(separator: ",")
        let enumeration = "{\"values\":[{\"enabledTests\":[\(tests)]}]}"
        try? Data(enumeration.utf8).write(to: URL(filePath: path))
    }

    private func write(_ text: String, toPathAfter option: String, in arguments: [String], fileName: String) {
        let directory = URL(filePath: argument(after: option, in: arguments))
        try? Data(text.utf8).write(to: directory.appending(path: fileName))
    }
}

func argument(after option: String, in arguments: [String]) -> String {
    guard let index = arguments.firstIndex(of: option), index + 1 < arguments.count else { return "" }
    return arguments[index + 1]
}

/// Remembers facts a fake tool observed while the runner was inside it.
private final class Observations: @unchecked Sendable {
    private let stateLock = NSLock()
    private var observedFacts: [String] = []

    var facts: [String] { stateLock.withLock { observedFacts } }

    func note(_ fact: String) {
        stateLock.withLock { observedFacts.append(fact) }
    }
}

/// Lets a fake inside the harness act on what exists only after the harness does, such as a job's id.
private final class DeferredAction: @unchecked Sendable {
    private let stateLock = NSLock()
    private var deferred: (() -> Void)?

    var action: (() -> Void)? {
        get { stateLock.withLock { deferred } }
        set { stateLock.withLock { deferred = newValue } }
    }

    func run() { action?() }
}

private struct Harness {
    let root: URL
    let paths: MacTestPaths
    let store: JobStore
    let workspaces: WorkspaceStore
    let workspaceID: WorkspaceID
    let layout: WorkspaceLayout
    let tools: FakeTools
    let runner: JobRunner
    let events = EventLog()
    let desktop: FakeDesktop

    /// The session the runner leads, for the fake desktop.
    static let runnerSessionID: Int32 = 700

    var locks: LockTable { LockTable(paths: paths) }

    /// With `isDeviceSetInsideAllowedRoot` false the pool's device set lives next to its allowed root, not in it.
    init(
        schemes: [String] = ["Fixture"],
        isDeviceSetInsideAllowedRoot: Bool = true,
        freeBytes: Int = 100 * 1_000_000_000,
        desktopApps: [DesktopApp] = [],
        appendBehavior: @escaping @Sendable (_ arguments: [String], _ harness: HarnessPaths) -> Int32 = { _, _ in 0 },
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        paths = makeTestPaths(root: root)
        store = JobStore(paths: paths)
        workspaces = WorkspaceStore(paths: paths)
        workspaceID = try workspaces.initialize(sourcePath: "/src/app", branch: nil, now: Date())
        layout = workspaces.layout(for: workspaceID)
        let harnessPaths = HarnessPaths(
            layout: layout, locks: LockTable(paths: paths), userTemporaryDirectory: paths.userTemporaryDirectory)
        let allowedRoot = root.appending(path: "sims", directoryHint: .isDirectory)
        let deviceSet = (isDeviceSetInsideAllowedRoot ? allowedRoot : root.appending(path: "elsewhere"))
            .appending(path: "Devices", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: deviceSet, withIntermediateDirectories: true)
        desktop = FakeDesktop(apps: desktopApps, eventLog: events)
        let events = events
        tools = FakeTools(schemes: schemes, simulatorDataDirectory: deviceSet) {
            events.append("xcodebuild \($0.first ?? "")")
            return appendBehavior($0, harnessPaths)
        }
        let poolConfiguration = SimulatorPoolConfiguration(
            allowedRoot: allowedRoot, deviceSetDirectory: deviceSet, passesSetArgument: false,
            goldens: SimulatorPoolConfiguration.production.goldens, commandTimeoutSeconds: 11, bootTimeoutSeconds: 22)
        runner = JobRunner(
            paths: paths, tools: tools, now: now, lockPollInterval: 0.02,
            simulatorPoolConfiguration: poolConfiguration, desktop: desktop.preparation,
            readFreeBytes: { _ in freeBytes }, processCheckInterval: 0.01,
            sessionID: Self.runnerSessionID)

        try FileManager.default.createDirectory(
            at: layout.sourceDirectory.appending(path: "Fixture.xcodeproj"), withIntermediateDirectories: true)
    }

    func submit(
        action: JobAction = .build,
        platform: Platform = .macos,
        kind: TestKind? = nil,
        edit: (inout JobRequest) -> Void = { _ in }
    ) throws -> JobID {
        var request = JobRequest(
            workspaceID: workspaceID.rawValue, action: action, platform: platform, kind: kind,
            subdir: nil, workspaceFile: nil, project: nil, scheme: nil, device: nil, only: [],
            includePerformance: false, client: .agent, lockWaitSeconds: 30, submittedAt: Date())
        edit(&request)
        return try store.create(request, now: Date())
    }

    func status(of id: JobID) throws -> JobStatus {
        try ContractJSON.read(JobStatus.self, from: store.files(for: id).status)
    }

    func summary(of id: JobID) throws -> ResultSummary {
        try ContractJSON.read(ResultSummary.self, from: layout.resultsDirectory(for: id).appending(path: "summary.json"))
    }

    func log(of id: JobID) throws -> String {
        try store.readLog(id, fromOffset: 0, maxBytes: Int.max).text
    }

    func addPackageManifest() throws {
        try Data("// swift-tools-version: 6.0\n".utf8).write(to: layout.sourceDirectory.appending(path: "Package.swift"))
    }
}

/// What a fake tool needs to know about the workspace it is pretending to build in.
private struct HarnessPaths: Sendable {
    let layout: WorkspaceLayout
    let locks: LockTable
    let userTemporaryDirectory: URL

    var productsDirectory: URL { layout.derivedDataDirectory.appending(path: "Build/Products", directoryHint: .isDirectory) }

    func writeXctestrun(platform: Platform) {
        let marker = platform == .macos ? "macosx" : "iphonesimulator"
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict>
            <key>__xctestrun_metadata__</key><dict><key>FormatVersion</key><integer>1</integer></dict>
            <key>UnitTests</key><dict><key>BlueprintName</key><string>UnitTests</string></dict>
            <key>UITests</key><dict><key>BlueprintName</key><string>UITests</string><key>IsUITestBundle</key><true/>
            <key>TestHostPath</key><string>__TESTROOT__/Debug/UITests-Runner.app</string>
            <key>UITargetAppPath</key><string>__TESTROOT__/Debug/App.app</string></dict>
            </dict></plist>
            """
        try? FileManager.default.createDirectory(at: productsDirectory, withIntermediateDirectories: true)
        try? Data(plist.utf8).write(to: productsDirectory.appending(path: "Fixture_\(marker)27.2-arm64.xctestrun"))
    }
}

private let failingXunit = """
    <testsuites><testsuite name="x">
    <testcase classname="Pkg.Tests" name="testA"/>
    <testcase classname="Pkg.Tests" name="testB"><failure message="boom"/></testcase>
    </testsuite></testsuites>
    """

private let passingXunit = """
    <testsuites><testsuite name="x"><testcase classname="Pkg.Tests" name="testA"/></testsuite></testsuites>
    """

private let emptyXunit = """
    <testsuites><testsuite name="x" tests="0"></testsuite></testsuites>
    """

private func isPackageTestRun(_ arguments: [String]) -> Bool { arguments.starts(with: ["swift", "test"]) }

private func isBuildForTesting(_ arguments: [String]) -> Bool { arguments.first == "build-for-testing" }

@Suite struct JobRunnerTests {
    @Test func successfulBuildPassesAndWritesAllResultFiles() throws {
        let harness = try Harness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit()

        let exitCode = harness.runner.run(id)

        #expect(exitCode == 0)
        let status = try harness.status(of: id)
        #expect(status.state == .finished)
        #expect(status.outcome == .passed)
        #expect(status.exitCode == 0)
        #expect(try harness.summary(of: id).counts == nil)
        let result = try #require(try harness.store.readResult(id))
        #expect(result.outcome == .passed)
        #expect(result.resultsDirectory == harness.layout.resultsDirectory(for: id).path)
        let lastResult = try #require(try harness.workspaces.readMeta(harness.workspaceID).lastResult)
        #expect(lastResult.jobID == id.rawValue)
        #expect(lastResult.outcome == .passed)
        #expect(try harness.log(of: id).contains("[mac-run] Job \(id) finished: passed"))
        #expect(try harness.log(of: id).contains("[mac-run] Took build at "))
    }

    @Test func cleanMovesDerivedDataToTheTrashBeforeBuildingAndLogsIt() throws {
        let harness = try Harness(appendBehavior: { arguments, paths in
            // The old products are gone by the time xcodebuild starts.
            arguments.first == "build" && FileManager.default.fileExists(atPath: paths.layout.derivedDataDirectory.path)
                ? 1 : 0
        })
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let staleProduct = harness.layout.derivedDataDirectory.appending(path: "Build/old.o")
        try FileManager.default.createDirectory(
            at: staleProduct.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: staleProduct)
        let id = try harness.submit { $0.clean = true }

        #expect(harness.runner.run(id) == 0)

        let log = try harness.log(of: id)
        #expect(log.contains("[mac-run] Clean: moved workspaces/\(harness.workspaceID.rawValue)/DerivedData to the trash"))
        #expect(!FileManager.default.fileExists(atPath: staleProduct.path))
        let trash = harness.paths.root.appending(path: ".trash")
        #expect(try FileManager.default.contentsOfDirectory(atPath: trash.path).count == 1)
    }

    @Test func cleanIsFineWhenDerivedDataIsMissing() throws {
        let harness = try Harness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        try FileManager.default.removeItem(at: harness.layout.derivedDataDirectory)
        let id = try harness.submit { $0.clean = true }

        #expect(harness.runner.run(id) == 0)

        #expect(try harness.log(of: id).contains("[mac-run] Clean: nothing to move"))
    }

    @Test func withoutCleanDerivedDataStaysAndNothingIsLoggedAboutIt() throws {
        let harness = try Harness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit()

        #expect(harness.runner.run(id) == 0)

        #expect(FileManager.default.fileExists(atPath: harness.layout.derivedDataDirectory.path))
        #expect(try !harness.log(of: id).contains("Clean:"))
    }

    @Test func cleanThatCannotMoveEndsTheJobWithAnErrorBeforeBuilding() throws {
        let harness = try Harness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        // A file where the trash folder belongs makes the deletion fail.
        try Data().write(to: harness.paths.root.appending(path: ".trash"))
        let id = try harness.submit { $0.clean = true }

        #expect(harness.runner.run(id) == 70)

        let status = try harness.status(of: id)
        #expect(status.outcome == .error)
        #expect(status.message.contains("workspaces/\(harness.workspaceID.rawValue)/DerivedData"))
        #expect(harness.tools.calls(startingWith: "build").isEmpty)
    }

    @Test func failedBuildReportsBuildErrorsAndExitCodeTwo() throws {
        let harness = try Harness(appendBehavior: { arguments, _ in arguments.first == "build" ? 65 : 0 })
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit()

        #expect(harness.runner.run(id) == 2)

        #expect(try harness.status(of: id).outcome == .buildFailed)
        let buildErrors = try harness.summary(of: id).buildErrors
        #expect(buildErrors == [BuildIssue(message: "boom", file: "/a/B.swift", line: 3)])
    }

    @Test func lockTimeoutReportsTheHolderAndLogsTheWaitingMessage() throws {
        let harness = try Harness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let holder = LockHolder(jobID: "20250101-000000-aaaaaa", client: .ci, since: Date())
        let buildLock = try #require(try LockAcquisition.tryAcquire(harness.locks.lock(for: .build), holder: holder))
        defer { buildLock.release() }
        let id = try harness.submit { $0.lockWaitSeconds = 1 }

        #expect(harness.runner.run(id) == 3)

        let status = try harness.status(of: id)
        #expect(status.outcome == .lockTimeout)
        #expect(status.message.hasPrefix("Gave up after 1 s waiting for build: held by ci job 20250101-000000-aaaaaa"))
        let log = try harness.log(of: id)
        #expect(log.contains("[mac-run] Waiting for build: 1st in line; held by ci job 20250101-000000-aaaaaa since "))
    }

    @Test func buildLockIsReleasedBeforeTheDesktopLockIsTaken() throws {
        let observations = Observations()
        let harness = try Harness(appendBehavior: { arguments, paths in
            if isBuildForTesting(arguments) { paths.writeXctestrun(platform: .macos) }
            if arguments.first == "test-without-building" {
                observations.note("build held: \(LockAcquisition.isHeld(paths.locks.lock(for: .build)))")
                observations.note("mac-desktop held: \(LockAcquisition.isHeld(paths.locks.lock(for: .macDesktop)))")
            }
            return 0
        })
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, kind: .unit)

        #expect(harness.runner.run(id) == 0)

        #expect(observations.facts == ["build held: false", "mac-desktop held: true"])
    }

    @Test func cancelRequestedBeforeStartFinishesCancelledWithoutRunningTools() throws {
        let harness = try Harness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit()
        try harness.store.requestCancel(id)

        #expect(harness.runner.run(id) == 5)

        let status = try harness.status(of: id)
        #expect(status.state == .cancelled)
        #expect(status.outcome == .cancelled)
        #expect(harness.tools.calls.isEmpty)
    }

    private static let stoppedBuildMessage = "The build was stopped after 5 minutes. You can submit the job again."

    enum CompileEnding { case atTheLimit, cancelled, cancelledAtTheLimit }

    @Test(arguments: [CompileEnding.atTheLimit, .cancelled, .cancelledAtTheLimit])
    func aHungCompileIsStoppedBeforeTheBuildLockIsReleased(ending: CompileEnding) throws {
        let cancel = DeferredAction()
        let stopped = Observations()
        let hang = DeferredAction()
        let harness = try Harness { arguments, _ in
            if arguments.first == "build" {
                cancel.run()
                hang.run()
            }
            return 0
        }
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let child = RunningProcess(name: "sleep", pid: 801, executablePath: "/bin/sleep", startedAt: 1)
        let other = RunningProcess(name: "sleep", pid: 901, executablePath: "/bin/sleep", startedAt: 1)
        harness.desktop.setProcesses([child, other])
        harness.desktop.setSessionIDs([801: Harness.runnerSessionID, 901: 750])
        harness.desktop.setQuitObserver { [locks = harness.locks] _ in
            let isBuildHeld = LockAcquisition.currentHolder(of: locks.lock(for: .build)) != nil
            stopped.note(isBuildHeld ? "under the build lock" : "without the build lock")
        }
        if ending != .cancelled { harness.tools.makeCompileTimeOut() }
        // The compile hangs until its child is asked to quit.
        if ending == .cancelled {
            hang.action = { [events = harness.events] in
                let deadline = Date().addingTimeInterval(2)
                while Date() < deadline && !events.events.contains("quit 801") { Thread.sleep(forTimeInterval: 0.01) }
            }
        }
        let id = try harness.submit()
        if ending != .atTheLimit { cancel.action = { [store = harness.store] in try? store.requestCancel(id) } }

        let exitCode = harness.runner.run(id)

        let isCancelled = ending != .atTheLimit
        #expect(exitCode == (isCancelled ? 5 : 2))
        #expect(try harness.status(of: id).message == (isCancelled ? "Cancelled" : Self.stoppedBuildMessage))
        #expect(harness.events.events.filter { $0.hasPrefix("quit") } == ["quit 801"])
        #expect(stopped.facts == ["under the build lock"])
        #expect(LockAcquisition.currentHolder(of: harness.locks.lock(for: .build)) == nil)
    }

    @Test func aPackageCompileHasTheTimeLimit() throws {
        let harness = try Harness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        try harness.addPackageManifest()
        harness.tools.makeCompileTimeOut()
        let id = try harness.submit(action: .test, kind: .package)

        #expect(harness.runner.run(id) == 2)

        #expect(try harness.status(of: id).message == Self.stoppedBuildMessage)
        #expect(harness.tools.calls(startingWith: "swift").map(\.timeoutSeconds) == [300])
    }

    @Test func theCompileOfTheHiddenUITestsHasTheTimeLimit() throws {
        let harness = try Harness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        try harness.paths.createDirectories()
        let layer = harness.root.appending(path: "layer", directoryHint: .isDirectory)
        for folder in HiddenUIPlan.layerModules + [HiddenUIPlan.layerTestFolder] {
            try FileManager.default.createDirectory(at: layer.appending(path: folder), withIntermediateDirectories: true)
        }
        let source = harness.layout.sourceDirectory.appending(path: "Test.swift")
        try Data("import XCTest\n".utf8).write(to: source)
        let listDirectory = harness.layout.derivedDataDirectory.appending(
            path: "Build/Intermediates.noindex/App.build/Debug/UITests.build/Objects-normal/arm64")
        try FileManager.default.createDirectory(at: listDirectory, withIntermediateDirectories: true)
        try Data(source.path.utf8).write(to: listDirectory.appending(path: "UITests.SwiftFileList"))
        harness.tools.makeCompileTimeOut()
        let id = try harness.submit(action: .test, kind: .hiddenUI)
        let execution = JobExecution(
            id: id, request: try harness.store.readRequest(id), workspaceID: harness.workspaceID,
            runner: harness.runner)
        let buildDirectory = harness.layout.derivedDataDirectory.appending(path: "HiddenUI")

        let error = #expect(throws: JobVerdict.self) {
            _ = try execution.buildHiddenUITests(
                targets: ["UITests"], configurationFolder: "Debug", layer: layer,
                package: buildDirectory.appending(path: "package"), scratch: buildDirectory.appending(path: "build"))
        }

        #expect(error?.message == Self.stoppedBuildMessage)
        #expect(harness.tools.calls(startingWith: "swift").map(\.timeoutSeconds) == [300])
    }

    @Test func subdirectoryEscapingTheSourceTreeFailsTheJob() throws {
        let harness = try Harness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let outside = harness.root.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: harness.layout.sourceDirectory.appending(path: "escape"), withDestinationURL: outside)
        let id = try harness.submit { $0.subdir = "escape" }

        #expect(harness.runner.run(id) == 70)

        let status = try harness.status(of: id)
        #expect(status.state == .failed)
        #expect(status.outcome == .error)
        #expect(status.message.contains("--subdir \"escape\" resolves outside"))
        #expect(harness.tools.calls.isEmpty)
    }

    @Test func schemeIsChosenFromTheXcodebuildListing() throws {
        let harness = try Harness(schemes: ["Chosen"])
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit()

        #expect(harness.runner.run(id) == 0)

        let build = try #require(harness.tools.calls(startingWith: "build").first)
        #expect(argument(after: "-scheme", in: build.arguments) == "Chosen")
        #expect(try harness.log(of: id).contains("scheme Chosen"))
    }

    @Test func performanceTestsAreSkippedUnlessRequested() throws {
        let skipped = try testWithoutBuildingArguments(kind: .ui)
        let notSkipped = try testWithoutBuildingArguments(kind: .ui) { $0.includePerformance = true }

        #expect(skipped.filter { $0.hasPrefix("-skip-testing:") } == ["-skip-testing:UITests/UITests/testLaunchPerformance()"])
        #expect(notSkipped.contains { $0.hasPrefix("-skip-testing:") } == false)
    }

    @Test func uiTestsGetATimeLimitDefaultingTo300SecondsAndUnitTestsDoNot() throws {
        let defaultLimit = try testWithoutBuildingArguments(kind: .ui)
        let customLimit = try testWithoutBuildingArguments(kind: .ui) { $0.testTimeoutSeconds = 60 }
        let allKinds = try testWithoutBuildingArguments(kind: .all)
        let unit = try testWithoutBuildingArguments(kind: .unit)

        #expect(argument(after: "-default-test-execution-time-allowance", in: defaultLimit) == "300")
        #expect(argument(after: "-default-test-execution-time-allowance", in: customLimit) == "60")
        #expect(argument(after: "-maximum-test-execution-time-allowance", in: customLimit) == "600")
        #expect(argument(after: "-test-timeouts-enabled", in: allKinds) == "YES")
        #expect(!unit.contains("-test-timeouts-enabled"))
    }

    @Test func iosTestsRunOnACopyThatIsShutDownAndDeletedAfterwards() throws {
        let harness = try makeTestHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, platform: .iosSimulator, kind: .unit)

        #expect(harness.runner.run(id) == 0)

        let copyName = "mac-node copy sim-slot-1 job \(id.rawValue)"
        let test = try #require(harness.tools.calls(startingWith: "test-without-building").last)
        #expect(argument(after: "-destination", in: test.arguments) == "id=COPY-1")
        #expect(test.arguments.contains("-only-testing:UnitTests"))
        let enumeration = try #require(harness.tools.calls.first { $0.arguments.contains("-enumerate-tests") })
        #expect(argument(after: "-destination", in: enumeration.arguments) == "id=COPY-1")
        #expect(try harness.log(of: id).contains("Using simulator \(copyName) (COPY-1), a copy of iPhone 17"))
        #expect(harness.tools.simctlSubcommands.contains(["clone", "GOLDEN-1", copyName]))
        #expect(harness.tools.simctlSubcommands.suffix(2) == [["shutdown", "COPY-1"], ["delete", "COPY-1"]])
        #expect(harness.tools.remainingCopies.isEmpty)
    }

    @Test func iosCopyIsCheckedInWhenTheTestsFail() throws {
        let harness = try makeTestHarness(testExitStatus: 1)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, platform: .iosSimulator, kind: .unit)

        #expect(harness.runner.run(id) == 1)

        #expect(harness.tools.simctlSubcommands.contains(["delete", "COPY-1"]))
        #expect(harness.tools.remainingCopies.isEmpty)
    }

    @Test func iosUnitTestsRunSeriallyAndMacOSUnitTestsDoNot() throws {
        let iosHarness = try makeTestHarness()
        defer { try? FileManager.default.removeItem(at: iosHarness.root) }
        _ = iosHarness.runner.run(try iosHarness.submit(action: .test, platform: .iosSimulator, kind: .unit))
        let iosTest = try #require(iosHarness.tools.calls(startingWith: "test-without-building").last)

        let macOSHarness = try makeTestHarness(platform: .macos)
        defer { try? FileManager.default.removeItem(at: macOSHarness.root) }
        _ = macOSHarness.runner.run(try macOSHarness.submit(action: .test, platform: .macos, kind: .unit))
        let macOSTest = try #require(macOSHarness.tools.calls(startingWith: "test-without-building").last)

        #expect(argument(after: "-parallel-testing-enabled", in: iosTest.arguments) == "NO")
        #expect(!macOSTest.arguments.contains("-parallel-testing-enabled"))
        #expect(macOSHarness.tools.simctlSubcommands.isEmpty)
    }

    @Test func deviceSetOutsideTheAllowedRootFailsTheJobWithoutCallingSimctl() throws {
        let harness = try makeTestHarness(isDeviceSetInsideAllowedRoot: false)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, platform: .iosSimulator, kind: .unit)

        #expect(harness.runner.run(id) == 70)

        let status = try harness.status(of: id)
        #expect(status.outcome == .error)
        #expect(status.message.contains("which is not under"))
        #expect(harness.tools.simctlSubcommands.isEmpty)
        #expect(harness.tools.calls(startingWith: "test-without-building").isEmpty)
    }

    @Test func unresponsiveSimulatorServiceFailsTheJob() throws {
        let harness = try makeTestHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        harness.tools.makeSimctlTimeOut(subcommand: "list")
        let id = try harness.submit(action: .test, platform: .iosSimulator, kind: .unit)

        #expect(harness.runner.run(id) == 70)

        let status = try harness.status(of: id)
        #expect(status.outcome == .error)
        #expect(status.message.contains("The simulator service is not responding"))
        #expect(harness.tools.calls(startingWith: "test-without-building").isEmpty)
    }

    @Test func cancelDuringSimulatorCheckOutFinishesCancelledNotWithASimctlError() throws {
        let harness = try makeTestHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, platform: .iosSimulator, kind: .unit)
        harness.tools.makeSimctlFail(subcommand: "bootstatus") { try? harness.store.requestCancel(id) }

        #expect(harness.runner.run(id) == 5)

        let status = try harness.status(of: id)
        #expect(status.state == .cancelled)
        #expect(status.outcome == .cancelled)
        #expect(harness.tools.calls(startingWith: "test-without-building").isEmpty)
        #expect(harness.tools.remainingCopies.isEmpty)
    }

    @Test func waitingMessageNamesPlaceAheadWaiterAndHolder() {
        let holder = LockHolder(jobID: "20250101-000000-aaaaaa", client: .agent, since: Date())
        let waiterAhead = LockWaiter(
            owner: .job(id: "20250101-000001-bbbbbb"), client: .ci, submittedAt: Date(), lockNames: ["build"])
        let build = NamedLock(name: "build", fileURL: URL(filePath: "/unused"))

        func message(position: Int, ahead: LockWaiter?, holder: LockHolder?) -> String {
            let place = WaitingPlace(
                position: position, waiterDirectlyAhead: ahead, firstCandidateHolder: holder)
            return place.waitingMessage(for: [build])
        }

        let first = message(position: 1, ahead: nil, holder: holder)
        #expect(first.hasPrefix("Waiting for build: 1st in line; held by agent job 20250101-000000-aaaaaa since "))
        #expect(first.hasSuffix("…"))
        #expect(
            message(position: 3, ahead: waiterAhead, holder: nil)
                == "Waiting for build: 3rd in line, behind ci job 20250101-000001-bbbbbb…")
        #expect(message(position: 2, ahead: waiterAhead, holder: holder).contains("2nd in line, behind ci job 20250101-000001-bbbbbb; held by agent job"))
    }

    @Test func waitingMessageJoinsCandidateNamesWithOr() {
        let slots = Resource.simSlots.map { NamedLock(name: $0.rawValue, fileURL: URL(filePath: "/unused")) }
        let place = WaitingPlace(
            position: 1, waiterDirectlyAhead: nil, firstCandidateHolder: nil)

        #expect(place.waitingMessage(for: slots) == "Waiting for sim-slot-1 or sim-slot-2: 1st in line…")
    }

    @Test(arguments: [(1, "1st"), (2, "2nd"), (3, "3rd"), (4, "4th"), (11, "11th"), (12, "12th"), (13, "13th"), (21, "21st"), (22, "22nd"), (101, "101st"), (111, "111th")])
    func waitingMessageUsesOrdinals(position: Int, ordinal: String) {
        let build = NamedLock(name: "build", fileURL: URL(filePath: "/unused"))
        let place = WaitingPlace(
            position: position, waiterDirectlyAhead: nil, firstCandidateHolder: nil)

        #expect(place.waitingMessage(for: [build]) == "Waiting for build: \(ordinal) in line…")
    }

    @Test func userFacingDescriptionsPreferTheErrorsOwnWording() {
        let swiftError = ProjectDetectionError.missingPackageManifest(directory: "/src")
        let posixError = NSError(
            domain: NSPOSIXErrorDomain, code: 2, userInfo: [NSLocalizedDescriptionKey: "Lock failed"])

        #expect(describeForUser(swiftError) == swiftError.description)
        #expect(describeForUser(posixError) == "Lock failed")
    }

    @Test func macOSUITestsRunFromTheStageOnTheInternalDisk() throws {
        let harness = try makeTestHarness(platform: .macos)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, platform: .macos, kind: .ui)

        #expect(harness.runner.run(id) == 0)

        let stage = harness.paths.stageRoot.appending(path: harness.workspaceID.rawValue, directoryHint: .isDirectory)
        let products = harness.layout.derivedDataDirectory.appending(path: "Build/Products", directoryHint: .isDirectory)
        let copy = try #require(harness.tools.calls.first { $0.executable == "/opt/homebrew/bin/rsync" })
        #expect(
            copy.arguments == [
                "-a", "--delete", "--delete-excluded", "--include=/Debug/***", "--include=/Fixture_macosx27.2-arm64.xctestrun",
                "--exclude=*", products.path + "/", stage.path + "/",
            ])
        let stagedXctestrun = stage.appending(path: "Fixture_macosx27.2-arm64.xctestrun")
        let test = try #require(harness.tools.calls(startingWith: "test-without-building").last)
        #expect(argument(after: "-xctestrun", in: test.arguments) == stagedXctestrun.path)
        let enumeration = try #require(harness.tools.calls.first { $0.arguments.contains("-enumerate-tests") })
        #expect(argument(after: "-xctestrun", in: enumeration.arguments) == stagedXctestrun.path)
        #expect(FileManager.default.fileExists(atPath: stage.appending(path: ".last-used").path))
        #expect(try harness.log(of: id).contains("[mac-run] Staged "))
    }

    @Test func macOSUnitTestsAreNotStaged() throws {
        let harness = try makeTestHarness(platform: .macos)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, platform: .macos, kind: .unit)

        #expect(harness.runner.run(id) == 0)

        #expect(harness.tools.calls.allSatisfy { $0.executable != "/opt/homebrew/bin/rsync" })
        #expect(!FileManager.default.fileExists(atPath: harness.paths.stageRoot.path))
    }

    @Test func iosTestsAreNotStaged() throws {
        let harness = try makeTestHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, platform: .iosSimulator, kind: .all)

        #expect(harness.runner.run(id) == 0)

        #expect(harness.tools.calls.allSatisfy { $0.executable != "/opt/homebrew/bin/rsync" })
        #expect(!FileManager.default.fileExists(atPath: harness.paths.stageRoot.path))
    }

    @Test func tooLittleFreeSpaceFailsTheJobBeforeCopyingOrTesting() throws {
        let harness = try Harness(freeBytes: 12_300_000_000) { arguments, paths in
            if isBuildForTesting(arguments) { paths.writeXctestrun(platform: .macos) }
            return 0
        }
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, platform: .macos, kind: .ui)

        #expect(harness.runner.run(id) == 70)

        let status = try harness.status(of: id)
        #expect(status.outcome == .error)
        #expect(status.message.hasPrefix("The internal disk has 12.3 GB free; staging "))
        #expect(status.message.contains("less than the 20 GB minimum"))
        #expect(harness.tools.calls.allSatisfy { $0.executable != "/opt/homebrew/bin/rsync" })
        #expect(harness.tools.calls(startingWith: "test-without-building").isEmpty)
    }

    @Test func evictsTheStageOfAnotherWorkspaceAndLogsIt() throws {
        let harness = try makeTestHarness(platform: .macos)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let otherID = "0123456789abcdef"
        let otherStage = harness.paths.stageRoot.appending(path: otherID, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: otherStage, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: otherStage.appending(path: "old.bin"))
        let id = try harness.submit(action: .test, platform: .macos, kind: .ui)
        let tightRunner = JobRunner(
            paths: harness.paths, tools: harness.tools, now: { Date() }, lockPollInterval: 0.02,
            simulatorPoolConfiguration: harness.runner.simulatorPoolConfiguration, desktop: harness.runner.desktop,
            readFreeBytes: { _ in TestStagePlanner.minimumFreeBytesAfterStaging - 1_000 })

        #expect(tightRunner.run(id) == 0)

        #expect(!FileManager.default.fileExists(atPath: otherStage.path))
        #expect(try harness.log(of: id).contains("[mac-run] Evicted the stage of workspace \(otherID) ("))
        let gcLog = try String(contentsOf: harness.paths.gcLogFile, encoding: .utf8)
        #expect(gcLog.contains("path=stage/\(otherID)"))
    }

    @Test func rsyncFailureFailsTheJobWithItsErrorText() throws {
        let harness = try makeTestHarness(platform: .macos)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        harness.tools.makeRsyncFail(withError: "rsync: disk full")
        let id = try harness.submit(action: .test, platform: .macos, kind: .ui)

        #expect(harness.runner.run(id) == 70)

        #expect(try harness.status(of: id).message.contains("rsync: disk full"))
        #expect(harness.tools.calls(startingWith: "test-without-building").isEmpty)
    }

    // MARK: Desktop preparation

    private func makeDesktopHarness(platform: Platform = .macos) throws -> Harness {
        try Harness(
            desktopApps: [makeDesktopApp("Terminal", pid: 996), makeDesktopApp("System Settings", pid: 17843)],
            appendBehavior: { arguments, paths in
                if isBuildForTesting(arguments) { paths.writeXctestrun(platform: platform) }
                return 0
            })
    }

    @Test(arguments: [TestKind.ui, TestKind.all])
    func macOSUITestRunsHideOtherAppsBeforeTheTestsAndLogIt(kind: TestKind) throws {
        let harness = try makeDesktopHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, platform: .macos, kind: kind)

        #expect(harness.runner.run(id) == 0)

        let events = harness.events.events
        let hideIndex = try #require(events.firstIndex(of: "hide 996"))
        let testIndex = try #require(events.firstIndex(of: "xcodebuild test-without-building"))
        #expect(hideIndex < testIndex)
        #expect(events.filter { $0.hasPrefix("activate") }.isEmpty)
        #expect(try harness.log(of: id).contains("[mac-run] Hid Terminal (pid 996), System Settings (pid 17843)\n"))
    }

    @Test func aSystemDialogOnScreenEndsAMacOSUITestRunWithAnErrorBeforeTheTests() throws {
        let harness = try makeDesktopHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        harness.desktop.setSystemDialogs([makePrivacyDialog()])
        let id = try harness.submit(action: .test, platform: .macos, kind: .ui)

        #expect(harness.runner.run(id) == 70)

        let status = try harness.status(of: id)
        #expect(status.outcome == .error)
        #expect(status.message.hasPrefix("A system dialog (UserNotificationCenter) is on builder's desktop at 100,200 400x300; someone at the Mac must answer it"))
        #expect(harness.tools.calls(startingWith: "test-without-building").isEmpty)
        #expect(harness.events.events.allSatisfy { !$0.hasPrefix("hide") })
    }

    @Test func macOSUnitTestsAndIOSUITestsLeaveTheDesktopAlone() throws {
        let unitHarness = try makeDesktopHarness()
        defer { try? FileManager.default.removeItem(at: unitHarness.root) }
        _ = unitHarness.runner.run(try unitHarness.submit(action: .test, platform: .macos, kind: .unit))

        let iosHarness = try makeDesktopHarness(platform: .iosSimulator)
        defer { try? FileManager.default.removeItem(at: iosHarness.root) }
        _ = iosHarness.runner.run(try iosHarness.submit(action: .test, platform: .iosSimulator, kind: .ui))

        #expect(unitHarness.events.events.allSatisfy { !$0.hasPrefix("hide") })
        #expect(iosHarness.events.events.allSatisfy { !$0.hasPrefix("hide") })
    }

    // MARK: Windows left open by the tests

    @Test func macOSUITestRunLogsAndWarnsAboutWindowsTheTestsLeftOpen() throws {
        let harness = try makeDesktopHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        harness.desktop.setWindowCountReadings([["Finder": 1], ["Finder": 3, "Safari": 1]])
        let id = try harness.submit(action: .test, platform: .macos, kind: .ui)

        _ = harness.runner.run(id)

        let warning = "Windows left open by the tests: Finder +2, Safari +1"
        #expect(try harness.log(of: id).contains("[mac-run] \(warning)\n"))
        #expect(try harness.summary(of: id).warnings == [warning])
    }

    @Test func macOSUITestRunWithNoNewWindowsHasNoWarning() throws {
        let harness = try makeDesktopHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        harness.desktop.setWindowCountReadings([["Finder": 2]])
        let id = try harness.submit(action: .test, platform: .macos, kind: .ui)

        _ = harness.runner.run(id)

        #expect(try !harness.log(of: id).contains("Windows left open"))
        #expect(try harness.summary(of: id).warnings == nil)
    }

    // MARK: Apps left running by the tests

    private func stopsTheAppLeftInTheStage(_ harness: Harness, _ id: JobID) throws {
        let inStage = harness.paths.stageRoot.appending(path: harness.workspaceID.rawValue)
            .appending(path: "Debug/Fixture.app/Contents/MacOS/Fixture").path
        let elsewhere = RunningProcess(name: "Fixture", pid: 7, executablePath: "/Applications/Fixture.app/Contents/MacOS/Fixture")
        harness.desktop.setProcesses([RunningProcess(name: "Fixture", pid: 22469, executablePath: inStage), elsewhere])

        _ = harness.runner.run(id)

        #expect(harness.events.events.contains("quit 22469"))
        #expect(!harness.events.events.contains("quit 7"))
        #expect(try harness.log(of: id).contains("[mac-run] Stopped Fixture (pid 22469), still running from stage\n"))
    }

    @Test func stopsTheAppLeftRunningWhenTheTestsPass() throws {
        let harness = try makeTestHarness(platform: .macos)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        try stopsTheAppLeftInTheStage(harness, try harness.submit(action: .test, platform: .macos, kind: .ui))
    }

    @Test func stopsTheAppLeftRunningWhenTheTestsFail() throws {
        let harness = try makeTestHarness(platform: .macos, testExitStatus: 65)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        try stopsTheAppLeftInTheStage(harness, try harness.submit(action: .test, platform: .macos, kind: .all))
    }

    @Test func stopsTheAppLeftRunningWhenTheJobIsCancelledDuringTheTests() throws {
        let cancelJob = DeferredAction()
        let harness = try Harness { arguments, paths in
            if isBuildForTesting(arguments) { paths.writeXctestrun(platform: .macos) }
            if arguments.first == "test-without-building" { cancelJob.run() }
            return 0
        }
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, platform: .macos, kind: .ui)
        cancelJob.action = { try? harness.store.requestCancel(id) }

        try stopsTheAppLeftInTheStage(harness, id)

        #expect(try harness.status(of: id).outcome == .cancelled)
    }

    @Test func stopsAppsLeftInAnyStageFolderBeforeAMacUITestRunStarts() throws {
        let harness = try makeTestHarness(platform: .macos)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let leftBySession = harness.paths.stageRoot.appending(path: "sessions/20261215-201541-468b8b/app/Fixture")
        let leftByOtherWorkspace = harness.paths.stageRoot.appending(path: "other-workspace/Debug/Fixture")
        harness.desktop.setProcesses([
            RunningProcess(name: "Fixture", pid: 27198, executablePath: leftBySession.path),
            RunningProcess(name: "Fixture", pid: 22614, executablePath: leftByOtherWorkspace.path),
            RunningProcess(name: "Fixture", pid: 7, executablePath: "/Applications/Fixture.app/Contents/MacOS/Fixture"),
        ])

        _ = harness.runner.run(try harness.submit(action: .test, platform: .macos, kind: .ui))

        let events = harness.events.events
        #expect(events.contains("quit 27198"))
        #expect(events.contains("quit 22614"))
        #expect(!events.contains("quit 7"))
    }

    @Test func leavesAppsAloneForUnitAndIOSRuns() throws {
        let harness = try makeTestHarness(platform: .macos)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let inStage = harness.paths.stageRoot.appending(path: harness.workspaceID.rawValue).appending(path: "App").path
        harness.desktop.setProcesses([RunningProcess(name: "App", pid: 5, executablePath: inStage)])

        _ = harness.runner.run(try harness.submit(action: .test, platform: .macos, kind: .unit))

        #expect(harness.events.events.allSatisfy { !$0.hasPrefix("quit") })
    }

    private func makeTestHarness(
        platform: Platform = .iosSimulator, isDeviceSetInsideAllowedRoot: Bool = true, testExitStatus: Int32 = 0
    ) throws -> Harness {
        try Harness(isDeviceSetInsideAllowedRoot: isDeviceSetInsideAllowedRoot) { arguments, paths in
            if isBuildForTesting(arguments) { paths.writeXctestrun(platform: platform) }
            return arguments.first == "test-without-building" ? testExitStatus : 0
        }
    }

    private func testWithoutBuildingArguments(
        kind: TestKind, edit: (inout JobRequest) -> Void = { _ in }
    ) throws -> [String] {
        let harness = try Harness(appendBehavior: { arguments, paths in
            if isBuildForTesting(arguments) { paths.writeXctestrun(platform: .macos) }
            return 0
        })
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, kind: kind, edit: edit)
        _ = harness.runner.run(id)
        return try #require(harness.tools.calls(startingWith: "test-without-building").last).arguments
    }
}

// MARK: - Screen lookup retry

private let screenLookupMessage = "Failed to look up screen 26: Failed to match screen with displayID 26."

private func resultsSummaryJSON(total: Int, passed: Int, failed: Int) -> String {
    "{\"totalTestCount\":\(total),\"passedTests\":\(passed),\"failedTests\":\(failed),\"skippedTests\":0,\"expectedFailures\":0}"
}

/// The tests tree of a UI test bundle; a test with a message failed with it, a test without one passed.
private func uiTestsJSON(_ tests: [(name: String, failureMessage: String?)]) -> String {
    let testCases = tests.map { test in
        let children = test.failureMessage.map { "[{\"name\":\"\($0)\",\"nodeType\":\"Failure Message\"}]" } ?? "[]"
        let result = test.failureMessage == nil ? "Passed" : "Failed"
        return "{\"name\":\"\(test.name)()\",\"nodeIdentifier\":\"Suite/\(test.name)()\",\"nodeType\":\"Test Case\",\"result\":\"\(result)\",\"children\":\(children)}"
    }
    return """
        {"testNodes":[{"name":"Plan","nodeType":"Test Plan","children":[{"name":"UITests","nodeType":"UI test bundle",
        "children":[{"name":"Suite","nodeType":"Test Suite","children":[\(testCases.joined(separator: ","))]}]}]}]}
        """
}

@Suite struct ScreenLookupRetryRunTests {
    /// A first run of four tests in which `failures` failed, and a re-run in which every re-run test passed.
    private func makeHarness(
        failures: [(name: String, message: String)], rerunTests: [String]? = nil, firstRunTotal: Int = 4,
        edit: @escaping @Sendable (_ testRunNumber: Int, _ harnessPaths: HarnessPaths) -> Void = { _, _ in }
    ) throws -> Harness {
        let testRuns = Observations()
        let harness = try Harness(appendBehavior: { arguments, paths in
            if isBuildForTesting(arguments) { paths.writeXctestrun(platform: .macos) }
            guard arguments.first == "test-without-building" else { return 0 }
            testRuns.note("run")
            edit(testRuns.facts.count, paths)
            return testRuns.facts.count == 1 && !failures.isEmpty ? 65 : 0
        })
        harness.tools.stubTestResults(
            bundleName: "test.xcresult",
            summary: resultsSummaryJSON(
                total: firstRunTotal, passed: firstRunTotal - failures.count, failed: failures.count),
            tests: uiTestsJSON(failures.map { ($0.name, $0.message) }))
        harness.tools.stubEnumeratedTests((0..<4).map { "UITests/Suite/test\($0)()" })
        let rerunNames = rerunTests ?? failures.filter { $0.message == screenLookupMessage }.map(\.name)
        harness.tools.stubTestResults(
            bundleName: "test-retry.xcresult",
            summary: resultsSummaryJSON(total: rerunNames.count, passed: rerunNames.count, failed: 0),
            tests: uiTestsJSON(rerunNames.map { ($0, nil) }))
        return harness
    }

    private func testRunCalls(_ harness: Harness) -> [ToolCall] {
        harness.tools.calls(startingWith: "test-without-building").filter { !$0.arguments.contains("-enumerate-tests") }
    }

    private func onlyTesting(_ call: ToolCall) -> [String] {
        call.arguments.filter { $0.hasPrefix("-only-testing:") }
    }

    @Test func rerunsScreenLookupFailuresOnceAndCountsThemPassedWhenTheRerunPasses() throws {
        let harness = try makeHarness(failures: [("testA", screenLookupMessage), ("testB", screenLookupMessage)])
        defer { try? FileManager.default.removeItem(at: harness.root) }
        harness.tools.printInNextTestRuns([
            ["[DisplayManager] Found 1 displays containing rect (0, 0, 1, 1): [2]"],
            ["[DisplayManager] Found 1 displays containing rect (0, 0, 1, 1): [26]"],
        ])
        let id = try harness.submit(action: .test, kind: .ui)

        #expect(harness.runner.run(id) == 0)

        let runs = testRunCalls(harness)
        #expect(runs.count == 2)
        #expect(onlyTesting(runs[1]) == ["-only-testing:UITests/Suite/testA()", "-only-testing:UITests/Suite/testB()"])
        #expect(!runs[1].arguments.contains { $0.hasPrefix("-skip-testing:") })
        #expect(argument(after: "-resultBundlePath", in: runs[1].arguments).hasSuffix("/test-retry.xcresult"))
        let summary = try harness.summary(of: id)
        #expect(summary.counts == TestCounts(total: 4, passed: 4, failed: 0, skipped: 0, expectedFailures: 0))
        #expect(summary.failures.isEmpty)
        let warnings = try #require(summary.warnings)
        #expect(warnings.count == 2)
        #expect(warnings[0].contains("Re-ran 2 tests that failed to look up screen 26"))
        #expect(warnings[0].contains("After the re-run: 2 passed, 0 failed again, 0 skipped."))
        #expect(warnings[1] == "Display IDs seen during the run: 2, 26")
        let log = try harness.log(of: id)
        #expect(log.contains("[mac-run] Re-ran 2 tests that failed to look up screen 26 (the display changed during the run)"))
        #expect(log.contains("[mac-run] Display IDs seen during the run: 2, 26"))
    }

    @Test func rerunsOnlyTheScreenLookupFailuresAndKeepsTheOtherFailure() throws {
        let harness = try makeHarness(
            failures: [("testA", screenLookupMessage), ("testB", "XCTAssertEqual failed")])
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, kind: .all)

        #expect(harness.runner.run(id) == 1)

        #expect(onlyTesting(testRunCalls(harness)[1]) == ["-only-testing:UITests/Suite/testA()"])
        #expect(try harness.status(of: id).message == "Tests failed: 1 of 4")
        #expect(try harness.summary(of: id).failures.map(\.test) == ["UITests/Suite/testB()"])
    }

    @Test func keepsTheFirstRunsFailureWhenItExecutedFewerTestsThanTheSchemeHas() throws {
        let harness = try makeHarness(
            failures: [("testA", screenLookupMessage), ("testB", screenLookupMessage)], firstRunTotal: 3)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, kind: .ui)

        #expect(harness.runner.run(id) == 1)

        #expect(try harness.summary(of: id).counts?.failed == 0)
        #expect(try harness.status(of: id).outcome == .testsFailed)
    }

    @Test func neverRerunsASecondTimeWhenTheRerunFailsTheSameWay() throws {
        let harness = try makeHarness(failures: [("testA", screenLookupMessage)])
        defer { try? FileManager.default.removeItem(at: harness.root) }
        harness.tools.stubTestResults(
            bundleName: "test-retry.xcresult", summary: resultsSummaryJSON(total: 1, passed: 0, failed: 1),
            tests: uiTestsJSON([("testA", screenLookupMessage)]))
        let id = try harness.submit(action: .test, kind: .ui)

        #expect(harness.runner.run(id) == 1)

        #expect(testRunCalls(harness).count == 2)
        #expect(try harness.summary(of: id).failures.map(\.test) == ["UITests/Suite/testA()"])
    }

    @Test func keepsTheFirstRunWhenTheRerunCannotBeRead() throws {
        let harness = try makeHarness(failures: [("testA", screenLookupMessage)])
        defer { try? FileManager.default.removeItem(at: harness.root) }
        harness.tools.makeTestRunThrow(number: 2)
        let id = try harness.submit(action: .test, kind: .ui)

        #expect(harness.runner.run(id) == 1)

        let summary = try harness.summary(of: id)
        #expect(summary.failures.map(\.test) == ["UITests/Suite/testA()"])
        #expect(try #require(summary.warnings?.first).hasPrefix("The re-run of 1 test could not be read; the first run stands"))
        let log = try harness.log(of: id)
        #expect(log.contains("[mac-run] The re-run of 1 test could not be read; the first run stands"))
        #expect(!log.contains("[mac-run] Re-ran"))
    }

    @Test func cancelDuringTheRerunEndsCancelledWithTheFirstRunsResults() throws {
        let cancelJob = DeferredAction()
        let harness = try makeHarness(failures: [("testA", screenLookupMessage)]) { testRunNumber, _ in
            if testRunNumber == 2 { cancelJob.run() }
        }
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, kind: .ui)
        cancelJob.action = { try? harness.store.requestCancel(id) }

        _ = harness.runner.run(id)

        #expect(try harness.status(of: id).outcome == .cancelled)
        #expect(try harness.summary(of: id).failures.map(\.test) == ["UITests/Suite/testA()"])
    }

    @Test func runsOnceAndAddsNoWarningWhenNoFailureIsAScreenLookupFailure() throws {
        let harness = try makeHarness(failures: [("testA", "XCTAssertEqual failed")])
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, kind: .ui)

        #expect(harness.runner.run(id) == 1)

        #expect(testRunCalls(harness).count == 1)
        #expect(try harness.summary(of: id).warnings == nil)
    }

    @Test func reportsSeveralDisplayIDsEvenWhenNothingIsRerun() throws {
        let harness = try makeHarness(failures: [])
        defer { try? FileManager.default.removeItem(at: harness.root) }
        harness.tools.printInNextTestRuns([[
            "[DisplayManager] Found 1 displays containing rect (0, 0, 1, 1): [2]",
            "[DisplayManager] Found 1 displays containing rect (0, 0, 1, 1): [26]",
        ]])
        let id = try harness.submit(action: .test, kind: .ui)

        #expect(harness.runner.run(id) == 0)

        #expect(try harness.summary(of: id).warnings == ["Display IDs seen during the run: 2, 26"])
    }

    @Test func doesNotRerunUnitTests() throws {
        let harness = try makeHarness(failures: [("testA", screenLookupMessage)])
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, kind: .unit)

        _ = harness.runner.run(id)

        #expect(testRunCalls(harness).count == 1)
    }
}

// MARK: - Temporary files

@Suite struct TemporaryFolderRunTests {
    private let buildEnvironment = TemporaryFolder.build.environment
    private let desktopEnvironment = TemporaryFolder.desktop.environment

    private func makeHarness(
        platform: Platform = .macos,
        duringTestRun: @escaping @Sendable (_ harnessPaths: HarnessPaths) -> Void = { _ in }
    ) throws -> Harness {
        try Harness(appendBehavior: { arguments, paths in
            if isBuildForTesting(arguments) { paths.writeXctestrun(platform: platform) }
            if arguments.first == "test-without-building" { duringTestRun(paths) }
            return 0
        })
    }

    private func testRunCalls(_ harness: Harness) -> [ToolCall] {
        harness.tools.calls(startingWith: "test-without-building")
    }

    @Test func theSuffixIsPassedToTheTestProcessesToo() {
        #expect(desktopEnvironment == [
            "DIRHELPER_USER_DIR_SUFFIX": "mn-d",
            "TEST_RUNNER_DIRHELPER_USER_DIR_SUFFIX": "mn-d",
        ])
    }

    @Test func aMacOSRunBuildsWithTheBuildFolderAndTestsWithTheDesktopFolder() throws {
        let harness = try makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }

        #expect(harness.runner.run(try harness.submit(action: .test, kind: .unit)) == 0)

        #expect(harness.tools.calls(startingWith: "build-for-testing").map(\.environment) == [buildEnvironment])
        #expect(testRunCalls(harness).map(\.environment) == [desktopEnvironment, desktopEnvironment])
    }

    @Test func anIOSRunOnlyBuildsWithATemporaryFolder() throws {
        let harness = try makeHarness(platform: .iosSimulator)
        defer { try? FileManager.default.removeItem(at: harness.root) }

        #expect(harness.runner.run(try harness.submit(action: .test, platform: .iosSimulator, kind: .unit)) == 0)

        #expect(harness.tools.calls(startingWith: "build-for-testing").map(\.environment) == [buildEnvironment])
        #expect(testRunCalls(harness).map(\.environment) == [[:], [:]])
    }

    @Test func theFolderIsEmptiedBeforeAndAfterTheTests() throws {
        let observations = Observations()
        let harness = try makeHarness(duringTestRun: { paths in
            let folder = paths.userTemporaryDirectory.appending(path: "mn-d")
            observations.note("left over: \(FileManager.default.fileExists(atPath: folder.appending(path: "leftover").path))")
            try? Data().write(to: folder.appending(path: "written-by-tests"))
        })
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let folder = harness.paths.userTemporaryDirectory.appending(path: "mn-d")
        try FileManager.default.createDirectory(at: folder.appending(path: "leftover"), withIntermediateDirectories: true)

        _ = harness.runner.run(try harness.submit(action: .test, kind: .unit))

        #expect(observations.facts.first == "left over: false")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [".trash"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: ".trash").path) == [])
    }

    @Test func aFolderThatCannotBeEmptiedDoesNotChangeTheOutcome() throws {
        let harness = try makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        try FileManager.default.createDirectory(at: harness.paths.userTemporaryDirectory, withIntermediateDirectories: true)
        try Data().write(to: harness.paths.userTemporaryDirectory.appending(path: "mn-d"))
        let id = try harness.submit(action: .test, kind: .unit)

        #expect(harness.runner.run(id) == 0)

        #expect(try harness.status(of: id).outcome == .passed)
        #expect(try harness.log(of: id).contains("Could not empty the temporary folder mn-d"))
    }

    @Test(arguments: [(Platform.macos, TestKind.unit), (.iosSimulator, .ui)])
    func testsThatRunInPlaceUseTheWorkspacesDerivedData(platform: Platform, kind: TestKind) throws {
        let harness = try makeHarness(platform: platform)
        defer { try? FileManager.default.removeItem(at: harness.root) }

        _ = harness.runner.run(try harness.submit(action: .test, platform: platform, kind: kind))

        let expected = harness.layout.derivedDataDirectory.path(percentEncoded: false)
        #expect(testRunCalls(harness).map { argument(after: "-derivedDataPath", in: $0.arguments) } == [expected, expected])
    }

    @Test func aMacUIRunKeepsDerivedDataInItsStageAndGivesTheAppTheDesktopFolder() throws {
        let harness = try makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }

        _ = harness.runner.run(try harness.submit(action: .test, kind: .ui))

        let stage = harness.paths.stageRoot.appending(path: harness.workspaceID.rawValue, directoryHint: .isDirectory)
        let expected = stage.appending(path: "DerivedData", directoryHint: .isDirectory).path(percentEncoded: false)
        #expect(testRunCalls(harness).map { argument(after: "-derivedDataPath", in: $0.arguments) } == [expected, expected])
        let testRun = try String(contentsOf: stage.appending(path: "Fixture_macosx27.2-arm64.xctestrun"), encoding: .utf8)
        #expect(testRun.contains("<key>DIRHELPER_USER_DIR_SUFFIX</key>"))
        #expect(testRun.contains("<string>mn-d</string>"))
    }
}

// MARK: - Package tests

@Suite struct PackageTestJobTests {
    private func makePackageHarness(
        duringTestRun: DeferredAction = DeferredAction(), testExitStatus: Int32 = 0, xunit: String? = nil,
        buildExitStatus: Int32 = 0
    ) throws -> Harness {
        let harness = try Harness(appendBehavior: { arguments, _ in
            guard isPackageTestRun(arguments) else { return buildExitStatus }
            if let xunit {
                try? Data(xunit.utf8).write(to: URL(filePath: argument(after: "--xunit-output", in: arguments)))
            }
            duringTestRun.run()
            return testExitStatus
        })
        try harness.addPackageManifest()
        return harness
    }

    @Test func aPackageJobWhoseTestsPassIsPassed() throws {
        let harness = try makePackageHarness(xunit: passingXunit)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, kind: .package)

        #expect(harness.runner.run(id) == 0)

        let status = try harness.status(of: id)
        #expect(status.outcome == .passed)
        #expect(status.message == "Tests passed: 1")
    }

    @Test func packageTestsThatRanNoTestsAreAnErrorNotAPass() throws {
        let harness = try makePackageHarness(xunit: emptyXunit)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, kind: .package)

        #expect(harness.runner.run(id) == 70)

        #expect(try harness.status(of: id).message == "swift test ran no tests")
    }

    @Test func packageTestsThatExitWithAFailureAndCountNoTestsAreFailed() throws {
        let harness = try makePackageHarness(testExitStatus: 1, xunit: emptyXunit)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, kind: .package)

        #expect(harness.runner.run(id) == 1)

        #expect(try harness.status(of: id).outcome == .testsFailed)
    }

    @Test func packageTestsTakeTheSecondSlotWhenTheFirstIsTaken() throws {
        let harness = try makePackageHarness(xunit: passingXunit)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let holder = LockHolder(jobID: "20250101-000000-aaaaaa", client: .ci, since: Date())
        let firstSlot = try #require(
            try LockAcquisition.tryAcquire(harness.locks.lock(for: .packageSlot1), holder: holder))
        defer { firstSlot.release() }
        let id = try harness.submit(action: .test, kind: .package) { $0.lockWaitSeconds = 1 }

        #expect(harness.runner.run(id) == 0)

        #expect(try harness.log(of: id).contains("[mac-run] Took package-slot-2 at "))
    }

    @Test(arguments: [(Resource.packageSlot1, "mn-p"), (.packageSlot2, "mn-q")])
    func aPackageTestRunUsesTheFolderOfItsSlot(freeSlot: Resource, folderName: String) throws {
        let harness = try makePackageHarness(xunit: passingXunit)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let takenSlot = try #require(Resource.packageSlots.first { $0 != freeSlot })
        let holder = LockHolder(jobID: "20250101-000000-aaaaaa", client: .ci, since: Date())
        let heldLock = try #require(try LockAcquisition.tryAcquire(harness.locks.lock(for: takenSlot), holder: holder))
        defer { heldLock.release() }

        _ = harness.runner.run(try harness.submit(action: .test, kind: .package) { $0.lockWaitSeconds = 1 })

        #expect(harness.tools.calls(startingWith: "swift").map { $0.environment["DIRHELPER_USER_DIR_SUFFIX"] }
            == ["mn-b", folderName])
    }

    @Test func thePackageTestFolderIsEmptiedBeforeAndAfterTheRun() throws {
        let duringTestRun = DeferredAction()
        let harness = try makePackageHarness(duringTestRun: duringTestRun, xunit: passingXunit)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let folder = harness.paths.userTemporaryDirectory.appending(path: "mn-p")
        try FileManager.default.createDirectory(at: folder.appending(path: "leftover"), withIntermediateDirectories: true)
        let observations = Observations()
        duringTestRun.action = {
            observations.note("left over: \(FileManager.default.fileExists(atPath: folder.appending(path: "leftover").path))")
            try? Data().write(to: folder.appending(path: "written-by-tests"))
        }

        _ = harness.runner.run(try harness.submit(action: .test, kind: .package))

        #expect(observations.facts == ["left over: false"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [".trash"])
    }

    @Test func packageThatDoesNotBuildIsABuildFailureAndNoTestRuns() throws {
        let harness = try makePackageHarness(buildExitStatus: 1)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, kind: .package)

        #expect(harness.runner.run(id) == 2)

        #expect(try harness.status(of: id).outcome == .buildFailed)
        #expect(harness.tools.calls(startingWith: "swift").map { $0.arguments[1] } == ["build"])
    }

    @Test func packageTestsWithoutXunitFilesAreAnErrorNotAPass() throws {
        let harness = try makePackageHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, kind: .package)

        #expect(harness.runner.run(id) == 70)

        #expect(try harness.status(of: id).message == "swift test produced no results")
    }

    @Test func packageTestsWithFailingXunitReportTestsFailed() throws {
        let harness = try makePackageHarness(testExitStatus: 1, xunit: failingXunit)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, kind: .package)

        #expect(harness.runner.run(id) == 1)

        let status = try harness.status(of: id)
        #expect(status.outcome == .testsFailed)
        #expect(status.message == "Tests failed: 1 of 2")
        let summary = try harness.summary(of: id)
        #expect(summary.counts?.total == 2)
        #expect(summary.failures.map(\.message) == ["boom"])
    }

    @Test func packageTestsCompileUnderTheBuildLockAndRunUnderAPackageSlot() throws {
        let observations = Observations()
        let harness = try Harness(appendBehavior: { arguments, paths in
            let isHeld = { (resource: Resource) in LockAcquisition.isHeld(paths.locks.lock(for: resource)) }
            observations.note("\(arguments[1]): build \(isHeld(.build)), slot \(isHeld(.packageSlot1))")
            return 0
        })
        defer { try? FileManager.default.removeItem(at: harness.root) }
        try harness.addPackageManifest()

        _ = harness.runner.run(try harness.submit(action: .test, kind: .package))

        #expect(observations.facts == ["build: build true, slot false", "test: build false, slot true"])
    }

    @Test func packageTestsWaitWhenBothPackageSlotsAreTaken() throws {
        let harness = try makePackageHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let holder = LockHolder(jobID: "20250101-000000-aaaaaa", client: .ci, since: Date())
        let slots = try Resource.packageSlots.map {
            try #require(try LockAcquisition.tryAcquire(harness.locks.lock(for: $0), holder: holder))
        }
        defer { slots.forEach { $0.release() } }
        let id = try harness.submit(action: .test, kind: .package) { $0.lockWaitSeconds = 1 }

        #expect(harness.runner.run(id) == 3)

        #expect(try harness.status(of: id).message.hasPrefix("Gave up after 1 s waiting for package-slot-1"))
        #expect(harness.tools.calls(startingWith: "swift").map { $0.arguments[1] } == ["build"])
    }

    @Test func packageTestsPastTheTimeLimitCountAsFailed() throws {
        let harness = try makePackageHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        harness.tools.makePackageTestRunTimeOut()
        let id = try harness.submit(action: .test, kind: .package)

        #expect(harness.runner.run(id) == 1)

        #expect(try harness.status(of: id).message == "Package tests were stopped after 10 minutes")
        #expect(harness.tools.calls(startingWith: "swift").map(\.timeoutSeconds) == [300, 600])
    }

    @Test func aCancelWinsOverThePackageTestTimeLimit() throws {
        let duringTestRun = DeferredAction()
        let harness = try makePackageHarness(duringTestRun: duringTestRun)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        harness.tools.makePackageTestRunTimeOut()
        let id = try harness.submit(action: .test, kind: .package)
        duringTestRun.action = { try? harness.store.requestCancel(id) }

        _ = harness.runner.run(id)

        #expect(try harness.status(of: id).outcome == .cancelled)
    }

    enum PackageRunEnding { case passed, failed, cancelled, timedOut }

    @Test(arguments: [PackageRunEnding.passed, .failed, .cancelled, .timedOut])
    func leftoverPackageTestsAreStoppedBeforeCompilingAndAfterTheRun(ending: PackageRunEnding) throws {
        let duringTestRun = DeferredAction()
        let harness = try makePackageHarness(
            duringTestRun: duringTestRun, testExitStatus: ending == .failed ? 1 : 0, xunit: failingXunit)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        if ending == .timedOut { harness.tools.makePackageTestRunTimeOut() }
        let bundle = harness.layout.derivedDataDirectory.appending(path: "SwiftPM/Tests.xctest").path(percentEncoded: false)
        let leftover = { (pid: Int32) in
            harness.desktop.setProcesses([RunningProcess(name: "xctest", pid: pid, executablePath: "/usr/bin/xctest")])
            harness.desktop.setLaunchArguments([pid: ["xctest", bundle]])
        }
        leftover(501)
        let id = try harness.submit(action: .test, kind: .package)
        let fileOfTheRun = harness.paths.userTemporaryDirectory.appending(path: "mn-p/written-by-tests")
        let observations = Observations()
        harness.desktop.setQuitObserver { [locks = harness.locks] pid in
            guard pid == 502 else { return }
            let isSlotHeld = LockAcquisition.isHeld(locks.lock(for: .packageSlot1))
            observations.note("slot held \(isSlotHeld), file \(FileManager.default.fileExists(atPath: fileOfTheRun.path))")
        }
        duringTestRun.action = {
            try? FileManager.default.createDirectory(
                at: fileOfTheRun.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data().write(to: fileOfTheRun)
            leftover(502)
            if ending == .cancelled { try? harness.store.requestCancel(id) }
        }

        _ = harness.runner.run(id)

        let stopsAndRuns = harness.events.events.filter { $0.hasPrefix("quit") || $0 == "xcodebuild swift" }
        #expect(stopsAndRuns == ["quit 501", "xcodebuild swift", "xcodebuild swift", "quit 502"])
        #expect(observations.facts == ["slot held true, file true"])
    }
}

// MARK: - Old test files

@Suite struct TestFileCleanupInJobTests {
    enum Ending { case passed, failed, cancelled }

    private func makeHarness(
        testExitStatus: Int32 = 0, onTestRun: DeferredAction = DeferredAction(), onTimeRead: DeferredAction = DeferredAction(),
        platform: Platform = .macos
    ) throws -> Harness {
        try Harness(
            appendBehavior: { arguments, paths in
                if isBuildForTesting(arguments) { paths.writeXctestrun(platform: platform) }
                guard arguments.first == "test-without-building" else { return 0 }
                onTestRun.run()
                return testExitStatus
            },
            now: {
                onTimeRead.run()
                return Date()
            })
    }

    @Test(arguments: [(TestKind.ui, Ending.passed), (.all, .failed), (.ui, .cancelled)])
    func aMacUIJobCleansAfterItsProcessesStoppedAndWhileItHoldsTheDesktop(kind: TestKind, ending: Ending) throws {
        let onTestRun = DeferredAction()
        let onTimeRead = DeferredAction()
        let harness = try makeHarness(
            testExitStatus: ending == .failed ? 65 : 0, onTestRun: onTestRun, onTimeRead: onTimeRead)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let paths = harness.paths
        try addOldTestFile(to: paths)
        let inStage = paths.stageRoot.appending(path: "\(harness.workspaceID)/Debug/Fixture.app/Contents/MacOS/Fixture")
        harness.desktop.setProcesses([RunningProcess(name: "Fixture", pid: 22469, executablePath: inStage.path)])
        let id = try harness.submit(action: .test, kind: kind)
        if ending == .cancelled { onTestRun.action = { try? harness.store.requestCancel(id) } }
        let observations = Observations()
        onTimeRead.action = { [events = harness.events, locks = harness.locks] in
            guard !paths.existsInHome(oldTestFilePath), LockAcquisition.isHeld(locks.lock(for: .macDesktop)) else { return }
            observations.note(events.events.contains("quit 22469") ? "after the app stopped" : "too early")
        }

        _ = harness.runner.run(id)

        let expectedOutcomes: [Ending: JobOutcome] = [.passed: .passed, .failed: .testsFailed, .cancelled: .cancelled]
        #expect(try harness.status(of: id).outcome == expectedOutcomes[ending])
        #expect(observations.facts.first == "after the app stopped")
        #expect(try harness.log(of: id).contains("[mac-run] Deleted from ~/Library/Containers/"))
        #expect(try String(contentsOf: paths.gcLogFile, encoding: .utf8).contains("rule=test-file-cleanup"))
    }

    @Test(arguments: [(Platform.macos, TestKind.unit), (.macos, .package), (.iosSimulator, .ui)])
    func otherJobsDeleteNothing(platform: Platform, kind: TestKind) throws {
        let harness = try makeHarness(platform: platform)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        try addOldTestFile(to: harness.paths)
        if kind == .package { try harness.addPackageManifest() }

        _ = harness.runner.run(try harness.submit(action: .test, platform: platform, kind: kind))

        #expect(harness.paths.existsInHome(oldTestFilePath))
    }

    @Test func aFolderThatCannotBeCleanedDoesNotChangeTheOutcome() throws {
        let harness = try makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        try addOldTestFile(to: harness.paths)
        // A file where the folder's trash belongs stops every deletion in that folder.
        let folder = harness.paths.homeDirectory.appending(path: oldTestFilePath).deletingLastPathComponent()
        try Data().write(to: folder.appending(path: ".trash"))
        let id = try harness.submit(action: .test, kind: .ui)

        #expect(harness.runner.run(id) == 0)

        #expect(try harness.status(of: id).outcome == .passed)
        #expect(try harness.log(of: id).contains("Could not clean ~/Library/Containers/"))
    }
}

@Suite struct TestMemoryLimitTests {
    private static let gigabyte: UInt64 = 1 << 30

    /// A package job whose test run lasts until `isOver` or two seconds pass.
    private func runPackageJob(
        holding footprint: UInt64, unkillable: Bool = false
    ) throws -> (status: JobStatus, events: [String], log: String) {
        let duringTestRun = DeferredAction()
        let harness = try Harness(appendBehavior: { arguments, _ in
            guard isPackageTestRun(arguments) else { return 0 }
            try? Data(passingXunit.utf8).write(to: URL(filePath: argument(after: "--xunit-output", in: arguments)))
            duringTestRun.run()
            return 0
        })
        defer { try? FileManager.default.removeItem(at: harness.root) }
        try harness.addPackageManifest()
        let bundle = harness.layout.packageScratchDirectory.appending(path: "Tests.xctest").path(percentEncoded: false)
        let id = try harness.submit(action: .test, kind: .package)
        duringTestRun.action = {
            try? LogFile.appendLine("◇ Test run started.", to: harness.store.files(for: id).log)
            try? LogFile.appendLine("◇ Test keepsTheSelection() started.", to: harness.store.files(for: id).log)
            harness.desktop.setFootprints([700: footprint])
            harness.desktop.setLaunchArguments([700: ["swiftpm-testing-helper", bundle]])
            if unkillable { harness.desktop.setUnkillablePIDs([700]) }
            harness.desktop.setProcesses(
                [RunningProcess(name: "swiftpm-testing-helper", pid: 700, executablePath: "/usr/bin/helper")],
                unquittablePIDs: [700])
            let deadline = Date().addingTimeInterval(footprint > 4 * Self.gigabyte ? 2 : 0.2)
            while Date() < deadline && !(harness.events.events.contains("force 700") && !unkillable) {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }

        _ = harness.runner.run(id)

        return (try harness.status(of: id), harness.events.events, try harness.log(of: id))
    }

    @Test func aTestProcessOverTheLimitIsKilledAndFailsTheJobWithItsSizeAndTest() throws {
        let run = try runPackageJob(holding: 5 * Self.gigabyte)

        #expect(run.status.outcome == .testsFailed)
        #expect(run.status.message
            == "swiftpm-testing-helper (pid 700) held 5.0 GB of memory, over the limit of 4 GB for a test process, "
            + "and was stopped; the test running was keepsTheSelection()")
        #expect(run.events.contains("force 700"))
        #expect(run.log.contains("Stopped swiftpm-testing-helper (pid 700) at the test memory limit"))
    }

    @Test func aTestProcessThatCannotBeKilledStillFailsTheJob() throws {
        let run = try runPackageJob(holding: 5 * Self.gigabyte, unkillable: true)

        #expect(run.status.outcome == .testsFailed)
        #expect(run.status.message.contains("and could not be stopped"))
    }

    @Test func aTestProcessUnderTheLimitIsLeftToFinish() throws {
        let run = try runPackageJob(holding: 3 * Self.gigabyte)

        #expect(run.status.outcome == .passed)
        #expect(run.log.contains("test memory limit") == false)
    }

    private static let testDaemon = RunningProcess(
        name: "testmanagerd", pid: 9461, executablePath: TestMemoryGuard.testDaemonPath)

    /// An Xcode job's harness in which `duringTests` runs when the tests start.
    private func makeXcodeHarness(platform: Platform = .macos, duringTests: DeferredAction = DeferredAction()) throws -> Harness {
        try Harness(appendBehavior: { arguments, paths in
            if isBuildForTesting(arguments) { paths.writeXctestrun(platform: platform) }
            if arguments.first == "test-without-building" { duringTests.run() }
            return 0
        })
    }

    /// Gives the guard up to two seconds to kill `pid`.
    private func waitForKill(of pid: Int32, in harness: Harness, seconds: TimeInterval = 2) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline && !harness.events.events.contains("force \(pid)") {
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    @Test func aTestProcessOverTheLimitFailsAMacOSUITestJob() throws {
        let duringTests = DeferredAction()
        let harness = try makeXcodeHarness(duringTests: duringTests)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let app = harness.paths.stageRoot.appending(path: "\(harness.workspaceID.rawValue)/Debug/App").path
        duringTests.action = {
            harness.desktop.setFootprints([700: 5 * Self.gigabyte])
            harness.desktop.setProcesses([RunningProcess(name: "App", pid: 700, executablePath: app)])
            waitForKill(of: 700, in: harness)
        }
        let id = try harness.submit(action: .test, platform: .macos, kind: .ui)

        _ = harness.runner.run(id)

        #expect(try harness.status(of: id).outcome == .testsFailed)
        #expect(try harness.status(of: id).message.hasPrefix("App (pid 700) held 5.0 GB"))
    }

    @Test func aBreachWhileTheTestsAreEnumeratedEndsTheJobBeforeTheyRun() throws {
        let harness = try makeXcodeHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let loader = harness.layout.derivedDataDirectory.appending(path: "Build/Products/Loader").path
        harness.tools.runDuringEnumeration {
            harness.desktop.setFootprints([700: 5 * Self.gigabyte])
            harness.desktop.setProcesses([RunningProcess(name: "Loader", pid: 700, executablePath: loader)])
            waitForKill(of: 700, in: harness)
        }
        let id = try harness.submit(action: .test, platform: .macos, kind: .unit)

        _ = harness.runner.run(id)

        #expect(try harness.status(of: id).outcome == .testsFailed)
        #expect(!harness.events.events.contains("xcodebuild test-without-building"))
    }

    @Test(arguments: [Platform.macos, Platform.iosSimulator])
    func testmanagerdThatGrowsDuringTheTestsIsKilledOnlyByAJobThatHoldsTheDesktop(platform: Platform) throws {
        let duringTests = DeferredAction()
        let harness = try makeXcodeHarness(platform: platform, duringTests: duringTests)
        defer { try? FileManager.default.removeItem(at: harness.root) }
        duringTests.action = {
            harness.desktop.setProcesses([Self.testDaemon])
            harness.desktop.setFootprints([9461: 5 * Self.gigabyte])
            waitForKill(of: 9461, in: harness, seconds: platform == .macos ? 2 : 0.3)
        }
        let id = try harness.submit(action: .test, platform: platform, kind: .unit)

        _ = harness.runner.run(id)

        #expect(harness.events.events.contains("force 9461") == (platform == .macos))
        #expect(try harness.status(of: id).outcome == (platform == .macos ? .testsFailed : .passed))
    }

    @Test func testmanagerdOverTheLimitBeforeTheTestsIsStoppedWithoutFailingTheJob() throws {
        let harness = try makeXcodeHarness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        harness.desktop.setProcesses([Self.testDaemon])
        harness.desktop.setFootprints([9461: 5 * Self.gigabyte])
        let id = try harness.submit(action: .test, platform: .macos, kind: .unit)

        _ = harness.runner.run(id)

        #expect(try harness.status(of: id).outcome == .passed)
        let events = harness.events.events
        let stopIndex = try #require(events.firstIndex(of: "force 9461"))
        let testIndex = try #require(events.firstIndex(of: "xcodebuild test-without-building"))
        #expect(stopIndex < testIndex)
        #expect(try harness.log(of: id).contains(
            "[mac-run] Stopped testmanagerd (pid 9461), over the test memory limit before the tests\n"))
    }

    @Test(arguments: [0, 1])
    func aJobOfAnotherKindFirstStopsItsWorkspacesLeftoverTests(scratchIndex: Int) throws {
        let harness = try Harness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let scratch = harness.layout.testScratchDirectories[scratchIndex]
        let bundle = scratch.appending(path: "Tests.xctest").path(percentEncoded: false)
        harness.desktop.setProcesses([RunningProcess(name: "helper", pid: 700, executablePath: "/usr/bin/helper")])
        harness.desktop.setLaunchArguments([700: ["helper", bundle]])
        let id = try harness.submit()

        _ = harness.runner.run(id)

        let events = harness.events.events
        let quitIndex = try #require(events.firstIndex(of: "quit 700"))
        let buildIndex = try #require(events.firstIndex(of: "xcodebuild build"))
        #expect(quitIndex < buildIndex)
    }
}
