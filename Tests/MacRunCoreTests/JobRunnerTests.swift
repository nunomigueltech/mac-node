import Foundation
import Testing

@testable import MacRunCore

private struct ToolCall {
    let executable: String
    let arguments: [String]
}

/// Answers every tool call the runner makes with a plausible success unless the test overrides it.
private final class FakeTools: ToolRunning, @unchecked Sendable {
    typealias AppendBehavior = @Sendable (_ arguments: [String]) -> Int32

    private let stateLock = NSLock()
    private var recordedCalls: [ToolCall] = []
    private let schemes: [String]
    private let appendBehavior: AppendBehavior

    init(schemes: [String], appendBehavior: @escaping AppendBehavior) {
        self.schemes = schemes
        self.appendBehavior = appendBehavior
    }

    var calls: [ToolCall] { stateLock.withLock { recordedCalls } }

    func calls(startingWith firstArgument: String) -> [ToolCall] {
        calls.filter { $0.arguments.first == firstArgument }
    }

    func run(_ executablePath: String, _ arguments: [String], currentDirectory: URL?) throws -> ProcessOutput {
        record(executablePath, arguments)
        return ProcessOutput(exitStatus: 0, standardOutput: Data(answer(to: arguments).utf8), standardError: Data())
    }

    func runAppendingOutput(
        _ executablePath: String,
        _ arguments: [String],
        currentDirectory: URL?,
        logFile: URL,
        onLaunch: (@Sendable (Int32) -> Void)?
    ) throws -> Int32 {
        record(executablePath, arguments)
        return appendBehavior(arguments)
    }

    private func record(_ executable: String, _ arguments: [String]) {
        stateLock.withLock { recordedCalls.append(ToolCall(executable: executable, arguments: arguments)) }
    }

    private func answer(to arguments: [String]) -> String {
        if arguments.contains("-list") {
            let quotedSchemes = schemes.map { "\"\($0)\"" }.joined(separator: ",")
            return "{\"project\":{\"schemes\":[\(quotedSchemes)]}}"
        }
        if arguments.starts(with: SimulatorSelection.listArguments) {
            return """
                {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-2":
                [{"udid":"SIM-1","name":"iPhone 17","isAvailable":true}]}}
                """
        }
        if arguments.contains("-enumerate-tests") {
            writeEnumeration(to: argument(after: "-test-enumeration-output-path", in: arguments))
            return ""
        }
        if arguments.starts(with: ["xcresulttool", "export"]) {
            write("[]", toPathAfter: "--output-path", in: arguments, fileName: "manifest.json")
            return ""
        }
        if arguments.starts(with: ["xcresulttool", "get", "build-results"]) {
            return "{\"errors\":[{\"message\":\"boom\",\"sourceURL\":\"file:///a/B.swift#StartingLineNumber=3\"}]}"
        }
        if arguments.starts(with: ["xcresulttool", "get", "test-results", "summary"]) {
            return "{\"totalTestCount\":3,\"passedTests\":3,\"failedTests\":0,\"skippedTests\":0,\"expectedFailures\":0}"
        }
        if arguments.starts(with: ["xcresulttool", "get", "test-results", "tests"]) {
            return "{\"testNodes\":[]}"
        }
        return ""
    }

    private func writeEnumeration(to path: String) {
        let enumeration = """
            {"values":[{"enabledTests":[
            {"identifier":"UITests/UITests/testLaunchPerformance()"},
            {"identifier":"UITests/UITests/testIncrement()"}]}]}
            """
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

private struct Harness {
    let root: URL
    let paths: MacTestPaths
    let store: JobStore
    let workspaces: WorkspaceStore
    let workspaceID: WorkspaceID
    let layout: WorkspaceLayout
    let tools: FakeTools
    let runner: JobRunner

    var locks: LockTable { LockTable(paths: paths) }

    init(
        schemes: [String] = ["Fixture"],
        appendBehavior: @escaping @Sendable (_ arguments: [String], _ harness: HarnessPaths) -> Int32 = { _, _ in 0 }
    ) throws {
        root = try makeTemporaryDirectory()
        paths = MacTestPaths(root: root)
        store = JobStore(paths: paths)
        workspaces = WorkspaceStore(paths: paths)
        workspaceID = try workspaces.initialize(sourcePath: "/src/app", branch: nil, now: Date())
        layout = workspaces.layout(for: workspaceID)
        let harnessPaths = HarnessPaths(layout: layout, locks: LockTable(paths: paths))
        tools = FakeTools(schemes: schemes) { appendBehavior($0, harnessPaths) }
        runner = JobRunner(paths: paths, tools: tools, now: { Date() }, lockPollInterval: 0.02)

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

    var productsDirectory: URL { layout.derivedDataDirectory.appending(path: "Build/Products", directoryHint: .isDirectory) }

    func writeXctestrun(platform: Platform) {
        let marker = platform == .macos ? "macosx" : "iphonesimulator"
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict>
            <key>__xctestrun_metadata__</key><dict><key>FormatVersion</key><integer>1</integer></dict>
            <key>UnitTests</key><dict><key>BlueprintName</key><string>UnitTests</string></dict>
            <key>UITests</key><dict><key>BlueprintName</key><string>UITests</string><key>IsUITestBundle</key><true/></dict>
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

    @Test func packageTestsWithoutXunitFilesCountAsBuildFailure() throws {
        let harness = try Harness()
        defer { try? FileManager.default.removeItem(at: harness.root) }
        try harness.addPackageManifest()
        let id = try harness.submit(action: .test, kind: .package)

        #expect(harness.runner.run(id) == 2)

        #expect(try harness.status(of: id).outcome == .buildFailed)
    }

    @Test func packageTestsWithFailingXunitReportTestsFailed() throws {
        let harness = try Harness(appendBehavior: { arguments, _ in
            try? Data(failingXunit.utf8).write(to: URL(filePath: argument(after: "--xunit-output", in: arguments)))
            return 1
        })
        defer { try? FileManager.default.removeItem(at: harness.root) }
        try harness.addPackageManifest()
        let id = try harness.submit(action: .test, kind: .package)

        #expect(harness.runner.run(id) == 1)

        let status = try harness.status(of: id)
        #expect(status.outcome == .testsFailed)
        #expect(status.message == "Tests failed: 1 of 2")
        let summary = try harness.summary(of: id)
        #expect(summary.counts?.total == 2)
        #expect(summary.failures.map(\.message) == ["boom"])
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
        #expect(log.contains("[mac-run] Waiting for build: ci job 20250101-000000-aaaaaa since "))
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
        let skipped = try testWithoutBuildingArguments(includePerformance: false)
        let notSkipped = try testWithoutBuildingArguments(includePerformance: true)

        #expect(skipped.filter { $0.hasPrefix("-skip-testing:") } == ["-skip-testing:UITests/UITests/testLaunchPerformance()"])
        #expect(notSkipped.contains { $0.hasPrefix("-skip-testing:") } == false)
    }

    @Test func iosTestsUseTheChosenSimulatorAndShutItDown() throws {
        let harness = try Harness(appendBehavior: { arguments, paths in
            if isBuildForTesting(arguments) { paths.writeXctestrun(platform: .iosSimulator) }
            return 0
        })
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, platform: .iosSimulator, kind: .unit)

        #expect(harness.runner.run(id) == 0)

        let test = try #require(harness.tools.calls(startingWith: "test-without-building").last)
        #expect(argument(after: "-destination", in: test.arguments) == "id=SIM-1")
        #expect(test.arguments.contains("-only-testing:UnitTests"))
        #expect(harness.tools.calls(startingWith: "simctl").contains { $0.arguments == ["simctl", "shutdown", "SIM-1"] })
        #expect(try harness.log(of: id).contains("Using simulator iPhone 17 (SIM-1)"))
    }

    @Test func waitingMessageNamesTheHolderOrJustTheLock() {
        let holder = LockHolder(jobID: "20250101-000000-aaaaaa", client: .agent, since: Date())

        let withHolder = JobExecution.waitingMessage(lockName: "build", holder: holder)

        #expect(withHolder.hasPrefix("Waiting for build: agent job 20250101-000000-aaaaaa since "))
        #expect(withHolder.hasSuffix("…"))
        #expect(JobExecution.waitingMessage(lockName: "build", holder: nil) == "Waiting for build…")
    }

    @Test func userFacingDescriptionsPreferTheErrorsOwnWording() {
        let swiftError = ProjectDetectionError.missingPackageManifest(directory: "/src")
        let posixError = NSError(
            domain: NSPOSIXErrorDomain, code: 2, userInfo: [NSLocalizedDescriptionKey: "Lock failed"])

        #expect(describeForUser(swiftError) == swiftError.description)
        #expect(describeForUser(posixError) == "Lock failed")
    }

    private func testWithoutBuildingArguments(includePerformance: Bool) throws -> [String] {
        let harness = try Harness(appendBehavior: { arguments, paths in
            if isBuildForTesting(arguments) { paths.writeXctestrun(platform: .macos) }
            return 0
        })
        defer { try? FileManager.default.removeItem(at: harness.root) }
        let id = try harness.submit(action: .test, kind: .ui) { $0.includePerformance = includePerformance }
        _ = harness.runner.run(id)
        return try #require(harness.tools.calls(startingWith: "test-without-building").last).arguments
    }
}
