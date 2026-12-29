import Foundation
import Testing

@testable import MacRunCore

private let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
private let workspaceID = "0123456789abcdef"
private let buildArguments = ["submit", "--workspace", workspaceID, "--action", "build", "--platform", "macos"]
private let unsafeValues = ["", "-evil", "a\0b", "a\nb", "a\rb"]

private func failureExitCode(_ arguments: [String]) -> Int32? {
    do {
        _ = try CommandParser.parse(arguments, now: fixedNow)
        return nil
    } catch {
        return (error as? CommandLineError)?.exitCode
    }
}

private func parseSubmit(_ extraArguments: [String]) throws -> JobRequest {
    guard case .submit(_, let request) = try CommandParser.parse(buildArguments + extraArguments, now: fixedNow) else {
        Issue.record("not a submit command")
        throw CommandLineError.internalFailure("not a submit command")
    }
    return request
}

private func testArguments(kind: String, platform: String = "macos", _ extra: [String] = []) -> [String] {
    ["submit", "--workspace", workspaceID, "--action", "test", "--platform", platform, "--kind", kind] + extra
}

private let malformedCommandLines: [[String]] = [
    [], ["bogus"], ["status", "--verbose"], ["status", "extra"], ["job"],
    ["workspace-init"], ["workspace-init", "--source-path"],
    ["workspace-init", "--source-path", "/a", "--source-path", "/b"],
    ["workspace-init", "--source-path", "/a", "--branch", "x", "--branch", "y"],
    buildArguments + ["--include-performance", "--include-performance"],
    buildArguments + ["--scheme"],
    buildArguments + ["--client", "ci", "--client", "agent"],
    ["submit", "--workspace", workspaceID, "--platform", "macos"],
    ["job", "20260101-101010-abcdef", "--follow", "--wait-seconds", "1"],
    Array(testArguments(kind: "unit").dropLast(2)),
    testArguments(kind: "ui", ["--test-timeout"]),
]

private let invalidCommandLines: [[String]] = [
    buildArguments + ["--kind", "unit"],
    testArguments(kind: "package", platform: "ios-sim"),
    testArguments(kind: "package", ["--workspace-file", "A.xcworkspace"]),
    testArguments(kind: "package", ["--project", "A.xcodeproj"]),
    testArguments(kind: "package", ["--scheme", "A"]),
    testArguments(kind: "package", ["--only", "A"]),
    testArguments(kind: "unit", ["--workspace-file", "A.xcworkspace", "--project", "A.xcodeproj"]),
    testArguments(kind: "unit", ["--device", "iPhone 17"]),
    buildArguments + ["--device", "iPhone 17"],
    testArguments(kind: "weird"),
    buildArguments.map { $0 == "macos" ? "tvos" : $0 },
    buildArguments.map { $0 == "build" ? "archive" : $0 },
    buildArguments + ["--client", "robot"],
    buildArguments + ["--lock-wait-seconds", "7201"],
    buildArguments + ["--lock-wait-seconds", "-1"],
    buildArguments + ["--lock-wait-seconds", "soon"],
    testArguments(kind: "ui", ["--test-timeout", "0"]),
    testArguments(kind: "ui", ["--test-timeout", "601"]),
    testArguments(kind: "ui", ["--test-timeout", "soon"]),
    testArguments(kind: "unit", ["--test-timeout", "60"]),
    testArguments(kind: "package", ["--test-timeout", "60"]),
    buildArguments + ["--test-timeout", "60"],
    ["submit", "--workspace", "XYZ", "--action", "build", "--platform", "macos"],
    ["job", "not-a-job"],
    ["job", "20260101-101010-abcdef", "--wait-seconds", "61"],
    ["job", "20260101-101010-abcdef", "--log-offset", "-1"],
    ["job", "20260101-101010-abcdef", "--max-log-bytes", "0"],
    ["job", "20260101-101010-abcdef", "--max-log-bytes", "1048577"],
]

// MARK: parsing

struct CommandParsingTests {
    @Test func parsesWorkspaceInit() throws {
        let command = try CommandParser.parse(
            ["workspace-init", "--source-path", "/home/agent/app", "--branch", "main"], now: fixedNow)

        #expect(command == .workspaceInit(sourcePath: "/home/agent/app", branch: "main", client: nil))
    }

    @Test func parsesWorkspaceInitWithAClient() throws {
        let command = try CommandParser.parse(
            ["workspace-init", "--source-path", "/home/ci/app", "--client", "ci"], now: fixedNow)

        #expect(command == .workspaceInit(sourcePath: "/home/ci/app", branch: nil, client: .ci))
    }

    @Test func workspaceInitRejectsAnUnknownClient() {
        #expect(failureExitCode(["workspace-init", "--source-path", "/a", "--client", "robot"]) == 65)
    }

    @Test func parsesGarbageCollectionDefaultsToARegularRealRun() throws {
        let command = try CommandParser.parse(["gc"], now: fixedNow)

        #expect(command == .gc(GarbageCollectionRequest(schedule: .regular, isDryRun: false, goneWorkspaces: [])))
    }

    @Test func parsesGarbageCollectionWithEveryOption() throws {
        let gone = try #require(WorkspaceID(validating: workspaceID))
        let otherGone = try #require(WorkspaceID(validating: "fedcba9876543210"))

        let nightly = try CommandParser.parse(
            ["gc", "--dry-run", "--nightly", "--gone-workspace", workspaceID, "--gone-workspace", "fedcba9876543210"],
            now: fixedNow)
        let weekly = try CommandParser.parse(["gc", "--weekly"], now: fixedNow)

        #expect(nightly == .gc(GarbageCollectionRequest(schedule: .nightly, isDryRun: true, goneWorkspaces: [gone, otherGone])))
        #expect(weekly == .gc(GarbageCollectionRequest(schedule: .weekly, isDryRun: false, goneWorkspaces: [])))
    }

    @Test func garbageCollectionRejectsNightlyTogetherWithWeekly() {
        #expect(failureExitCode(["gc", "--nightly", "--weekly"]) == 64)
    }

    @Test func garbageCollectionRejectsRepeatedFlagsAndUnknownArguments() {
        #expect(failureExitCode(["gc", "--dry-run", "--dry-run"]) == 64)
        #expect(failureExitCode(["gc", "--force"]) == 64)
        #expect(failureExitCode(["gc", "extra"]) == 64)
        #expect(failureExitCode(["gc", "--gone-workspace"]) == 64)
    }

    @Test(arguments: ["", "XYZ", "0123456789ABCDEF", "0123456789abcde", "../../etc"])
    func garbageCollectionRejectsABadGoneWorkspaceNamingIt(value: String) {
        let error = #expect(throws: CommandLineError.self) {
            try CommandParser.parse(["gc", "--gone-workspace", workspaceID, "--gone-workspace", value], now: fixedNow)
        }

        #expect(error?.exitCode == 65)
        #expect(error?.description.contains("\"\(value)\"") == true)
        #expect(error?.description.contains("--gone-workspace") == true)
    }

    @Test func parsesDrainWithAndWithoutResume() throws {
        #expect(try CommandParser.parse(["drain"], now: fixedNow) == .drain(isResume: false))
        #expect(try CommandParser.parse(["drain", "--resume"], now: fixedNow) == .drain(isResume: true))
    }

    @Test func parsesDoctorWithAndWithoutInteractive() throws {
        #expect(try CommandParser.parse(["doctor"], now: fixedNow) == .doctor(isInteractive: false))
        #expect(try CommandParser.parse(["doctor", "--interactive"], now: fixedNow) == .doctor(isInteractive: true))
    }

    @Test func parsesWorkspacesAndReapWithoutArguments() throws {
        #expect(try CommandParser.parse(["workspaces"], now: fixedNow) == .workspaces)
        #expect(try CommandParser.parse(["reap"], now: fixedNow) == .reap)
    }

    @Test(arguments: [
        ["workspaces", "--all"], ["reap", "--dry-run"], ["drain", "--resume", "--resume"], ["drain", "now"],
        ["doctor", "--interactive", "--interactive"], ["doctor", "--fix"],
    ])
    func rejectsOptionsTheNewSubcommandsDoNotTake(arguments: [String]) {
        #expect(failureExitCode(arguments) == 64)
    }

    @Test(arguments: ["workspaces", "gc", "drain", "reap", "doctor"])
    func theNewSubcommandsHaveUsageTextAndAreListedGenerally(subcommand: String) throws {
        guard case .help(let usage) = try CommandParser.parse([subcommand, "--help"], now: fixedNow) else {
            Issue.record("expected help")
            return
        }
        #expect(usage.hasPrefix("usage: mac-run \(subcommand)"))
        #expect(Usage.general.contains("  \(subcommand) "))
    }

    @Test func parsesSubmitWithDefaults() throws {
        let request = try parseSubmit([])

        #expect(request.workspaceID == workspaceID)
        #expect(request.action == .build)
        #expect(request.platform == .macos)
        #expect(request.kind == nil)
        #expect(request.only.isEmpty)
        #expect(!request.includePerformance)
        #expect(request.clean == nil)
        #expect(request.client == .agent)
        #expect(request.lockWaitSeconds == 3600)
        #expect(request.submittedAt == fixedNow)
    }

    @Test func parsesCleanForBuildsAndEveryTestKind() throws {
        #expect(try parseSubmit(["--clean"]).clean == true)
        for kind in ["package", "unit", "ui", "all"] {
            let request = try CommandParser.parse(testArguments(kind: kind, ["--clean"]), now: fixedNow)
            guard case .submit(_, let parsed) = request else {
                Issue.record("not a submit command")
                return
            }
            #expect(parsed.clean == true)
        }
    }

    @Test func parsesSubmitWithEveryOption() throws {
        let request = try CommandParser.parse(
            testArguments(
                kind: "ui", platform: "ios-sim",
                [
                    "--subdir", "App", "--project", "App.xcodeproj", "--scheme", "App", "--device", "iPhone 17",
                    "--only", "AppUITests/Login", "--only", "AppUITests/Logout", "--include-performance",
                    "--client", "ci", "--lock-wait-seconds", "30",
                ]), now: fixedNow)

        guard case .submit(_, let parsed) = request else {
            Issue.record("not a submit command")
            return
        }
        #expect(parsed.kind == .ui)
        #expect(parsed.platform == .iosSimulator)
        #expect(parsed.subdir == "App")
        #expect(parsed.project == "App.xcodeproj")
        #expect(parsed.scheme == "App")
        #expect(parsed.device == "iPhone 17")
        #expect(parsed.only == ["AppUITests/Login", "AppUITests/Logout"])
        #expect(parsed.includePerformance)
        #expect(parsed.client == .ci)
        #expect(parsed.lockWaitSeconds == 30)
    }

    @Test func parsesJobWithDefaultsAndOptions() throws {
        let id = try #require(JobID(validating: "20260101-101010-abcdef"))

        let defaults = try CommandParser.parse(["job", id.rawValue], now: fixedNow)
        let explicit = try CommandParser.parse(
            ["job", id.rawValue, "--wait-seconds", "60", "--log-offset", "12", "--max-log-bytes", "1048576"],
            now: fixedNow)

        #expect(defaults == .job(JobQuery(id: id, waitSeconds: 0, logOffset: 0, maxLogBytes: 65536)))
        #expect(explicit == .job(JobQuery(id: id, waitSeconds: 60, logOffset: 12, maxLogBytes: 1_048_576)))
    }

    @Test func parsesFollow() throws {
        let id = try #require(JobID(validating: "20260101-101010-abcdef"))

        let command = try CommandParser.parse(["job", id.rawValue, "--follow", "--log-offset", "5"], now: fixedNow)

        #expect(command == .followJob(id, logOffset: 5))
    }

    @Test func parsesTheOtherSubcommands() throws {
        let id = try #require(JobID(validating: "20260101-101010-abcdef"))

        #expect(try CommandParser.parse(["results", id.rawValue], now: fixedNow) == .results(id))
        #expect(try CommandParser.parse(["cancel", id.rawValue], now: fixedNow) == .cancel(id))
        #expect(try CommandParser.parse(["run-job", id.rawValue], now: fixedNow) == .runJob(id))
        #expect(try CommandParser.parse(["status"], now: fixedNow) == .status)
        #expect(try CommandParser.parse(["sims-setup"], now: fixedNow) == .simsSetup)
    }

    @Test func helpIsAvailableGloballyAndPerSubcommand() throws {
        #expect(try CommandParser.parse(["--help"], now: fixedNow) == .help(Usage.general))
        #expect(try CommandParser.parse(["submit", "--help"], now: fixedNow) == .help(Usage.submit))
        #expect(try CommandParser.parse(["job", "--help"], now: fixedNow) == .help(Usage.job))
        #expect(try CommandParser.parse(["sims-setup", "--help"], now: fixedNow) == .help(Usage.simsSetup))
    }

    @Test(arguments: malformedCommandLines)
    func rejectsMalformedCommandLinesAsUsageErrors(arguments: [String]) {
        #expect(failureExitCode(arguments) == 64)
    }

    @Test func testActionWithoutKindIsAUsageError() {
        #expect(failureExitCode(buildArguments.map { $0 == "build" ? "test" : $0 }) == 64)
    }

    @Test(arguments: invalidCommandLines)
    func rejectsInvalidCombinationsAndValuesAsInvalidInput(arguments: [String]) {
        #expect(failureExitCode(arguments) == 65)
    }

    @Test func acceptsTheRangeBoundaries() throws {
        #expect(try parseSubmit(["--lock-wait-seconds", "0"]).lockWaitSeconds == 0)
        #expect(try parseSubmit(["--lock-wait-seconds", "7200"]).lockWaitSeconds == 7200)
    }

    @Test func parsesTheTestTimeoutForUIAndAllRuns() throws {
        for kind in ["ui", "all"] {
            let request = try parseTestSubmit(kind: kind, ["--test-timeout", "60"])
            #expect(request.testTimeoutSeconds == 60)
        }
        #expect(try parseTestSubmit(kind: "ui", ["--test-timeout", "1"]).testTimeoutSeconds == 1)
        #expect(try parseTestSubmit(kind: "ui", ["--test-timeout", "600"]).testTimeoutSeconds == 600)
        #expect(try parseTestSubmit(kind: "ui").testTimeoutSeconds == nil)
    }

    private func parseTestSubmit(kind: String, _ extra: [String] = []) throws -> JobRequest {
        guard case .submit(_, let request) = try CommandParser.parse(testArguments(kind: kind, extra), now: fixedNow)
        else {
            throw CommandLineError.internalFailure("not a submit command")
        }
        return request
    }

    @Test func packageTestsAcceptOnlyPlatformFreeOptions() throws {
        let command = try CommandParser.parse(testArguments(kind: "package", ["--subdir", "Packages/Core"]), now: fixedNow)

        guard case .submit(_, let request) = command else {
            Issue.record("not a submit command")
            return
        }
        #expect(request.kind == .package)
        #expect(request.subdir == "Packages/Core")
    }
}

// MARK: free-form value validation

struct FreeFormValueValidationTests {
    @Test(arguments: unsafeValues)
    func rejectsUnsafeBranch(value: String) {
        #expect(failureExitCode(["workspace-init", "--source-path", "/a", "--branch", value]) == 65)
    }

    @Test(arguments: unsafeValues)
    func rejectsUnsafeSourcePath(value: String) {
        #expect(failureExitCode(["workspace-init", "--source-path", value]) == 65)
    }

    @Test(arguments: ["relative/path", "./here", "a b"])
    func rejectsRelativeSourcePath(value: String) {
        #expect(failureExitCode(["workspace-init", "--source-path", value]) == 65)
    }

    @Test(arguments: unsafeValues)
    func rejectsUnsafeScheme(value: String) {
        #expect(failureExitCode(buildArguments + ["--scheme", value]) == 65)
    }

    @Test(arguments: unsafeValues)
    func rejectsUnsafeDevice(value: String) {
        #expect(failureExitCode(buildArguments.map { $0 == "macos" ? "ios-sim" : $0 } + ["--device", value]) == 65)
    }

    @Test(arguments: unsafeValues)
    func rejectsUnsafeOnlyEntry(value: String) {
        #expect(failureExitCode(buildArguments + ["--only", "Good", "--only", value]) == 65)
    }

    @Test(arguments: unsafeValues)
    func rejectsUnsafeWorkspaceFile(value: String) {
        #expect(failureExitCode(buildArguments + ["--workspace-file", value]) == 65)
    }

    @Test(arguments: unsafeValues)
    func rejectsUnsafeProject(value: String) {
        #expect(failureExitCode(buildArguments + ["--project", value]) == 65)
    }

    @Test(arguments: unsafeValues)
    func rejectsUnsafeSubdir(value: String) {
        #expect(failureExitCode(buildArguments + ["--subdir", value]) == 65)
    }

    @Test(arguments: ["--subdir", "--workspace-file", "--project"], ["/abs/path", "../up", "a/../b", "a/.."])
    func rejectsAbsoluteAndParentRelativePaths(option: String, value: String) {
        #expect(failureExitCode(buildArguments + [option, value]) == 65)
    }

    @Test func errorNamesTheBadValueAndOption() {
        let error = #expect(throws: CommandLineError.self) {
            try CommandParser.parse(buildArguments + ["--scheme", "-evil"], now: fixedNow)
        }

        #expect(error?.description.contains("-evil") == true)
        #expect(error?.description.contains("--scheme") == true)
    }
}

// MARK: subcommand behaviour

/// Answers the `simctl` calls of `sims-setup` for a device set without any golden.
private final class FakeGoldenSimctl: ToolRunning, @unchecked Sendable {
    private let stateLock = NSLock()
    private var createdCount = 0

    func run(
        _ executablePath: String, _ arguments: [String], currentDirectory: URL?, timeoutSeconds: TimeInterval?,
        additionalEnvironment: [String: String]
    ) throws -> ProcessOutput {
        ProcessOutput(exitStatus: 0, standardOutput: Data(answer(to: Array(arguments.dropFirst())).utf8), standardError: Data())
    }

    func runAppendingOutput(
        _ executablePath: String, _ arguments: [String], currentDirectory: URL?, logFile: URL,
        timeoutSeconds: TimeInterval?,
        additionalEnvironment: [String: String], onLaunch: (@Sendable (Int32) -> Void)?
    ) throws -> Int32 {
        Issue.record("sims-setup must not run xcodebuild")
        return 0
    }

    private func answer(to simctlArguments: [String]) -> String {
        switch simctlArguments[0] {
        case "list" where simctlArguments[1] == "devices": return "{\"devices\":{}}"
        case "list":
            return """
                {"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2","isAvailable":true,
                "supportedDeviceTypes":[]}]}
                """
        case "create": return stateLock.withLock {
            createdCount += 1
            return "GOLDEN-\(createdCount)"
        }
        default: return ""
        }
    }
}

private struct Fixture {
    let root: URL
    let paths: MacTestPaths
    let launchedJobs = LaunchRecorder()
    var macRun: MacRun

    init(
        root: URL? = nil, launchError: Error? = nil, wifiStatus: WifiStatus? = nil,
        memoryPressure: MemoryPressure? = .normal,
        stopJob: @escaping @Sendable (JobID, Int32) throws -> Void = { _, _ in },
        desktop: FakeDesktop = FakeDesktop(eventLog: EventLog())
    ) throws {
        self.root = try root ?? makeTemporaryDirectory()
        paths = makeTestPaths(root: self.root)
        let deviceSet = self.root.appending(path: "Devices", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: deviceSet, withIntermediateDirectories: true)
        let simulatorTools = FakeGoldenSimctl()
        let recorder = launchedJobs
        macRun = MacRun(
            paths: paths,
            clock: { fixedNow },
            jobLaunching: JobLaunching(
                launch: { id in
                    if let launchError { throw launchError }
                    recorder.record(id)
                },
                stop: stopJob
            ),
            sessionLaunching: SessionLaunching(launch: { _ in }, stop: { _, _ in }),
            executableDirectory: { URL(filePath: "/opt/test-bin") },
            readWifiStatus: { wifiStatus },
            readMemoryPressure: { memoryPressure },
            simulatorPoolConfiguration: SimulatorPoolConfiguration(
                allowedRoot: self.root, deviceSetDirectory: deviceSet, passesSetArgument: false,
                goldens: SimulatorPoolConfiguration.production.goldens, commandTimeoutSeconds: 11, bootTimeoutSeconds: 22),
            tools: simulatorTools,
            desktop: desktop.preparation
        )
    }

    func json(_ arguments: [String]) throws -> [String: Any] {
        guard case .output(let text) = try macRun.run(arguments: arguments) else {
            throw CommandLineError.internalFailure("command did not print JSON")
        }
        return try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func failureExitCode(_ arguments: [String]) -> Int32? {
        do {
            _ = try macRun.run(arguments: arguments)
            return nil
        } catch {
            return error.exitCode
        }
    }

    func initializeWorkspace(sourcePath: String = "/home/agent/app") throws -> String {
        try #require(json(["workspace-init", "--source-path", sourcePath])["workspace_id"] as? String)
    }

    func createJob(
        workspace: String = workspaceID, log: String = "", client: ClientKind = .ci, submittedAt: Date = fixedNow
    ) throws -> JobID {
        let store = JobStore(paths: paths)
        let request = JobRequest(
            workspaceID: workspace, action: .test, platform: .macos, kind: .unit, subdir: nil,
            workspaceFile: nil, project: nil, scheme: nil, device: nil, only: [], includePerformance: false,
            client: client, lockWaitSeconds: 60, submittedAt: submittedAt)
        let id = try store.create(request, now: fixedNow)
        for line in log.split(separator: "\n") { try store.appendLog(String(line), to: id) }
        return id
    }
}

private final class LaunchRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [JobID] = []

    func record(_ id: JobID) {
        lock.lock()
        defer { lock.unlock() }
        ids.append(id)
    }

    var recordedIDs: [JobID] {
        lock.lock()
        defer { lock.unlock() }
        return ids
    }
}

struct WorkspaceInitCommandTests {
    @Test func printsWorkspaceIdRelativeSourcePathAndMeta() throws {
        let fixture = try Fixture()

        let output = try fixture.json(["workspace-init", "--source-path", "/home/agent/app", "--branch", "main"])

        let id = try #require(output["workspace_id"] as? String)
        #expect(id == WorkspaceID.forSourcePath("/home/agent/app").rawValue)
        #expect(output["src_path"] as? String == "\(id)/src/")
        let meta = try #require(output["meta"] as? [String: Any])
        #expect(meta["source_path"] as? String == "/home/agent/app")
        #expect(meta["branch"] as? String == "main")
        #expect(meta["created_at"] as? String == "2023-11-14T22:13:20Z")
    }
}

struct WorkspacesCommandTests {
    @Test func listsWorkspacesWithTheirClientBranchAndLastUse() throws {
        let fixture = try Fixture()
        _ = try fixture.json(["workspace-init", "--source-path", "/home/ci/app", "--branch", "main", "--client", "ci"])
        _ = try fixture.json(["workspace-init", "--source-path", "/home/agent/app"])

        let workspaces = try #require(fixture.json(["workspaces"])["workspaces"] as? [[String: Any]])

        let byPath = Dictionary(uniqueKeysWithValues: workspaces.map { ($0["source_path"] as? String ?? "", $0) })
        #expect(workspaces.count == 2)
        #expect(byPath["/home/ci/app"]?["client"] as? String == "ci")
        #expect(byPath["/home/ci/app"]?["branch"] as? String == "main")
        #expect(byPath["/home/ci/app"]?["workspace_id"] as? String == WorkspaceID.forSourcePath("/home/ci/app").rawValue)
        #expect(byPath["/home/ci/app"]?["last_used_at"] as? String == "2023-11-14T22:13:20Z")
        #expect(byPath["/home/agent/app"]?["client"] as? String == "agent")
        #expect(byPath["/home/agent/app"]?.keys.contains("branch") == false)
    }

    @Test func printsAgentForAMetaWrittenBeforeClientsExisted() throws {
        let fixture = try Fixture()
        let id = try fixture.initializeWorkspace()
        let metaFile = WorkspaceStore(paths: fixture.paths).layout(for: try #require(WorkspaceID(validating: id))).metaFile
        var meta = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: metaFile)) as? [String: Any])
        meta.removeValue(forKey: "client")
        try JSONSerialization.data(withJSONObject: meta).write(to: metaFile)

        let workspaces = try #require(fixture.json(["workspaces"])["workspaces"] as? [[String: Any]])

        #expect(workspaces.map { $0["client"] as? String } == ["agent"])
    }

    @Test func skipsAWorkspaceWhoseMetaCannotBeRead() throws {
        let fixture = try Fixture()
        _ = try fixture.initializeWorkspace(sourcePath: "/home/agent/app")
        let brokenID = try fixture.initializeWorkspace(sourcePath: "/home/agent/broken")
        let brokenMeta = WorkspaceStore(paths: fixture.paths)
            .layout(for: try #require(WorkspaceID(validating: brokenID))).metaFile
        try Data("not json".utf8).write(to: brokenMeta)

        let workspaces = try #require(fixture.json(["workspaces"])["workspaces"] as? [[String: Any]])

        #expect(workspaces.map { $0["source_path"] as? String } == ["/home/agent/app"])
    }

    @Test func printsAnEmptyListWithoutWorkspaces() throws {
        let fixture = try Fixture()

        #expect((try fixture.json(["workspaces"])["workspaces"] as? [Any])?.isEmpty == true)
    }
}

struct DrainCommandTests {
    private func submit(_ fixture: Fixture, workspace: String) -> Int32? {
        fixture.failureExitCode(["submit", "--workspace", workspace, "--action", "build", "--platform", "macos"])
    }

    @Test func drainingCreatesTheDrainFileAndReportsSafeToRestartWhenIdle() throws {
        let fixture = try Fixture()

        let output = try fixture.json(["drain"])

        #expect(output["draining"] as? Bool == true)
        #expect(output["running_jobs"] as? [String] == [])
        #expect(output["active_sessions"] as? [String] == [])
        #expect(output["safe_to_restart"] as? Bool == true)
        #expect(FileManager.default.fileExists(atPath: fixture.paths.drainFile.path))
    }

    @Test func drainingTwiceKeepsTheMacDraining() throws {
        let fixture = try Fixture()
        _ = try fixture.json(["drain"])

        let output = try fixture.json(["drain"])

        #expect(output["draining"] as? Bool == true)
        #expect(FileManager.default.fileExists(atPath: fixture.paths.drainFile.path))
    }

    @Test func resumingRemovesTheDrainFileAndIsRepeatable() throws {
        let fixture = try Fixture()
        _ = try fixture.json(["drain"])

        let resumed = try fixture.json(["drain", "--resume"])
        let resumedAgain = try fixture.json(["drain", "--resume"])

        #expect(resumed["draining"] as? Bool == false)
        #expect(resumedAgain["draining"] as? Bool == false)
        #expect(!FileManager.default.fileExists(atPath: fixture.paths.drainFile.path))
    }

    @Test func listsRunningJobsAndIsNotSafeToRestartWhileOneRuns() throws {
        let fixture = try Fixture()
        let running = try fixture.createJob()
        let finished = try fixture.createJob()
        try JobStore(paths: fixture.paths).writeStatus(
            JobStatus(state: .finished, message: "Done", updatedAt: fixedNow, outcome: .passed, exitCode: 0), for: finished)

        let output = try fixture.json(["drain"])

        #expect(output["running_jobs"] as? [String] == [running.rawValue])
        #expect(output["safe_to_restart"] as? Bool == false)
    }

    @Test func submitIsRefusedAsBusyWhileDrainingAndCreatesNoJob() throws {
        let fixture = try Fixture()
        let workspace = try fixture.initializeWorkspace()
        _ = try fixture.json(["drain"])

        let error = #expect(throws: CommandLineError.self) {
            try fixture.macRun.run(arguments: ["submit", "--workspace", workspace, "--action", "build", "--platform", "macos"])
        }

        #expect(error?.exitCode == 75)
        #expect(error?.description == "The Mac is draining for maintenance; run 'mac-test drain --resume' when done")
        #expect(try JobStore(paths: fixture.paths).listJobIDs().isEmpty)
        #expect(fixture.launchedJobs.recordedIDs.isEmpty)
    }

    @Test func submitWorksAgainAfterResuming() throws {
        let fixture = try Fixture()
        let workspace = try fixture.initializeWorkspace()
        _ = try fixture.json(["drain"])
        _ = try fixture.json(["drain", "--resume"])

        #expect(submit(fixture, workspace: workspace) == nil)
    }
}

struct DoctorCommandTests {
    @Test func printsTheChecksAndExitsSuccessfullyEvenWhenSomeFail() throws {
        let fixture = try Fixture()

        let checks = try #require(fixture.json(["doctor"])["checks"] as? [[String: Any]])

        #expect(checks.contains { $0["name"] as? String == "drain" })
        #expect(checks.allSatisfy { ["pass", "warn", "fail", "skip"].contains($0["status"] as? String ?? "") })
    }
}

struct GarbageCollectionCommandTests {
    @Test func exitsBusyWhileAnotherGarbageCollectionHoldsItsLock() throws {
        let fixture = try Fixture()
        try FileManager.default.createDirectory(at: fixture.paths.locksDirectory, withIntermediateDirectories: true)
        let held = try #require(
            try LockAcquisition.tryAcquire(NamedLock(name: "gc", fileURL: fixture.paths.gcLockFile), holder: nil))
        defer { held.release() }

        let error = #expect(throws: CommandLineError.self) { try fixture.macRun.run(arguments: ["gc", "--dry-run"]) }

        #expect(error?.exitCode == 75)
    }

    @Test func aDryRunPrintsTheReportContract() throws {
        let fixture = try Fixture()

        let output = try fixture.json(["gc", "--dry-run"])

        #expect(output["dry_run"] as? Bool == true)
        #expect(output["schedule"] as? String == "regular")
        #expect(output["actions"] as? [Any] != nil)
        #expect(output["reports"] as? [Any] != nil)
    }
}

struct SubmitCommandTests {
    @Test func queuesAJobAndLaunchesIt() throws {
        let fixture = try Fixture()
        let id = try fixture.initializeWorkspace()

        let output = try fixture.json(["submit", "--workspace", id, "--action", "build", "--platform", "macos"])

        let jobID = try #require(output["job_id"] as? String)
        #expect(output["workspace_id"] as? String == id)
        #expect(output["state"] as? String == "queued")
        #expect(fixture.launchedJobs.recordedIDs.map(\.rawValue) == [jobID])
        let request = try JobStore(paths: fixture.paths).readRequest(try #require(JobID(validating: jobID)))
        #expect(request.workspaceID == id)
    }

    @Test func rejectsAnUnknownWorkspace() throws {
        let fixture = try Fixture()

        #expect(fixture.failureExitCode(buildArguments) == 65)
        #expect(fixture.launchedJobs.recordedIDs.isEmpty)
        #expect(try JobStore(paths: fixture.paths).listJobIDs().isEmpty)
    }

    @Test func rejectsASubdirSymlinkThatEscapesTheSource() throws {
        let fixture = try Fixture()
        let id = try fixture.initializeWorkspace()
        let outside = try makeTemporaryDirectory()
        let sourceDirectory = WorkspaceStore(paths: fixture.paths).layout(for: try #require(WorkspaceID(validating: id)))
            .sourceDirectory
        try FileManager.default.createSymbolicLink(
            at: sourceDirectory.appending(path: "escape"), withDestinationURL: outside)

        let exitCode = fixture.failureExitCode(
            ["submit", "--workspace", id, "--action", "build", "--platform", "macos", "--subdir", "escape"])

        #expect(exitCode == 65)
        #expect(try JobStore(paths: fixture.paths).listJobIDs().isEmpty)
    }

    @Test func resolvesProjectRelativeToTheSourceRootNotTheSubdir() throws {
        let fixture = try Fixture()
        let id = try fixture.initializeWorkspace()
        let outside = try makeTemporaryDirectory()
        let sourceDirectory = WorkspaceStore(paths: fixture.paths).layout(for: try #require(WorkspaceID(validating: id)))
            .sourceDirectory
        try FileManager.default.createDirectory(
            at: sourceDirectory.appending(path: "App"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: sourceDirectory.appending(path: "App.xcodeproj"), withDestinationURL: outside)

        let exitCode = fixture.failureExitCode(
            [
                "submit", "--workspace", id, "--action", "build", "--platform", "macos",
                "--subdir", "App", "--project", "App.xcodeproj",
            ])

        #expect(exitCode == 65)
    }

    @Test func acceptsASubdirThatIsNotSyncedYet() throws {
        let fixture = try Fixture()
        let id = try fixture.initializeWorkspace()

        let output = try fixture.json(
            ["submit", "--workspace", id, "--action", "build", "--platform", "macos", "--subdir", "App"])

        #expect(output["state"] as? String == "queued")
    }

    @Test func recordsALaunchFailureAsAFailedJob() throws {
        struct LaunchFailure: Error, CustomStringConvertible { let description = "spawn failed" }
        let fixture = try Fixture(launchError: LaunchFailure())
        let id = try fixture.initializeWorkspace()

        let exitCode = fixture.failureExitCode(["submit", "--workspace", id, "--action", "build", "--platform", "macos"])

        #expect(exitCode == 70)
        let store = JobStore(paths: fixture.paths)
        let jobID = try #require(store.listJobIDs().first)
        let status = try store.readStatus(jobID, now: fixedNow)
        #expect(status.state == .failed)
        #expect(status.outcome == .error)
        #expect(status.exitCode == 70)
        #expect(status.message.contains("spawn failed"))
    }
}

struct JobCommandTests {
    @Test func printsStateAndLogFromAnOffset() throws {
        let fixture = try Fixture()
        let id = try fixture.createJob(log: "first\nsecond\nthird")

        let output = try fixture.json(["job", id.rawValue, "--log-offset", "6"])

        #expect(output["job_id"] as? String == id.rawValue)
        #expect(output["state"] as? String == "queued")
        #expect(output["message"] as? String == "Queued")
        #expect(output["updated_at"] as? String == "2023-11-14T22:13:20Z")
        #expect(output["outcome"] == nil)
        #expect(output["log"] as? String == "second\nthird\n")
        #expect(output["log_offset"] as? Int == 19)
        #expect(output["log_truncated"] as? Bool == false)
    }

    @Test func truncatesToTheLastLinesWithinMaxLogBytes() throws {
        let fixture = try Fixture()
        let id = try fixture.createJob(log: "first\nsecond\nthird")

        let output = try fixture.json(["job", id.rawValue, "--max-log-bytes", "10"])

        #expect(output["log"] as? String == "third\n")
        #expect(output["log_offset"] as? Int == 19)
        #expect(output["log_truncated"] as? Bool == true)
    }

    @Test func reportsTerminalOutcomeAndExitCode() throws {
        let fixture = try Fixture()
        let id = try fixture.createJob()
        try JobStore(paths: fixture.paths).writeStatus(
            JobStatus(state: .finished, message: "Done", updatedAt: fixedNow, outcome: .testsFailed, exitCode: 1),
            for: id)

        let output = try fixture.json(["job", id.rawValue])

        #expect(output["state"] as? String == "finished")
        #expect(output["outcome"] as? String == "tests_failed")
        #expect(output["exit_code"] as? Int == 1)
    }

    @Test func rejectsAnUnknownJob() throws {
        let fixture = try Fixture()

        #expect(fixture.failureExitCode(["job", "20260101-101010-abcdef"]) == 65)
    }

    @Test func followExitsWithTheJobsExitCodeOnceItIsTerminal() throws {
        let fixture = try Fixture()
        let id = try fixture.createJob(log: "done")
        try JobStore(paths: fixture.paths).writeStatus(
            JobStatus(state: .finished, message: "Done", updatedAt: fixedNow, outcome: .buildFailed, exitCode: 2),
            for: id)

        let result = try fixture.macRun.run(arguments: ["job", id.rawValue, "--follow"])

        #expect(result == .exitCode(2))
    }
}

struct ResultsCommandTests {
    private func finishJob(_ fixture: Fixture, summary: String?) throws -> JobID {
        let id = try fixture.createJob()
        let resultsDirectory = fixture.root.appending(path: "results-\(id)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: resultsDirectory, withIntermediateDirectories: true)
        if let summary {
            try Data(summary.utf8).write(to: resultsDirectory.appending(path: "summary.json"))
        }
        let store = JobStore(paths: fixture.paths)
        try store.writeResult(
            JobResult(outcome: .testsFailed, exitCode: 1, resultsDirectory: resultsDirectory.path, finishedAt: fixedNow),
            for: id)
        try store.writeStatus(
            JobStatus(state: .finished, message: "Done", updatedAt: fixedNow, outcome: .testsFailed, exitCode: 1),
            for: id)
        return id
    }

    @Test func embedsTheSummaryJSONUnchanged() throws {
        let fixture = try Fixture()
        let id = try finishJob(
            fixture,
            summary: #"{"counts":{"total":3,"passed":2,"failed":1,"skipped":0,"expected_failures":0},"failures":[{"test":"A/b","message":"boom","line":7}],"log_excerpt":[],"build_errors":[],"failure_screenshots":[]}"#
        )

        let output = try fixture.json(["results", id.rawValue])

        #expect(output["workspace_id"] as? String == workspaceID)
        #expect(output["state"] as? String == "finished")
        #expect(output["outcome"] as? String == "tests_failed")
        #expect(output["exit_code"] as? Int == 1)
        #expect(output["message"] as? String == "Done")
        #expect(output["results_directory"] as? String == fixture.root.appending(path: "results-\(id)").path)
        let summary = try #require(output["summary"] as? [String: Any])
        let counts = try #require(summary["counts"] as? [String: Int])
        #expect(counts == ["total": 3, "passed": 2, "failed": 1, "skipped": 0, "expected_failures": 0])
        let failures = try #require(summary["failures"] as? [[String: Any]])
        #expect(failures.first?["line"] as? Int == 7)
    }

    @Test func carriesTheMessageOfAJobThatEndedWithAnError() throws {
        let fixture = try Fixture()
        let id = try fixture.createJob()
        let dialogMessage = "A system dialog (UserNotificationCenter) is on builder's desktop; someone at the Mac must answer it. Nothing was clicked."
        try JobStore(paths: fixture.paths).writeStatus(
            JobStatus(state: .failed, message: dialogMessage, updatedAt: fixedNow, outcome: .error, exitCode: 70), for: id)

        let output = try fixture.json(["results", id.rawValue])

        #expect(output["outcome"] as? String == "error")
        #expect(output["message"] as? String == dialogMessage)
    }

    @Test func followedJobEndLineEndsWithTheJobMessage() throws {
        let id = try #require(JobID(validating: "20260131-140309-a1b2c3"))
        let status = JobStatus(state: .failed, message: "A system dialog is on the desktop", updatedAt: fixedNow, outcome: .error, exitCode: 70)

        let line = MacRun.followedJobEndLine(id, status, outcomeName: "error", exitCode: 70)

        #expect(line == "mac-run: job 20260131-140309-a1b2c3 failed: error (exit 70): A system dialog is on the desktop\n")
    }

    @Test func followedJobEndLineOmitsAnEmptyMessage() throws {
        let id = try #require(JobID(validating: "20260131-140309-a1b2c3"))
        let status = JobStatus(state: .finished, message: "", updatedAt: fixedNow, outcome: .passed, exitCode: 0)

        let line = MacRun.followedJobEndLine(id, status, outcomeName: "passed", exitCode: 0)

        #expect(line == "mac-run: job 20260131-140309-a1b2c3 finished: passed (exit 0)\n")
    }

    @Test func printsNullSummaryWhenTheRunnerWroteNone() throws {
        let fixture = try Fixture()
        let id = try finishJob(fixture, summary: nil)

        let output = try fixture.json(["results", id.rawValue])

        #expect(output["summary"] is NSNull)
        #expect(output["results_directory"] != nil)
    }

    @Test func printsNullSummaryForAJobThatIsStillRunning() throws {
        let fixture = try Fixture()
        let id = try fixture.createJob()

        let output = try fixture.json(["results", id.rawValue])

        #expect(output["state"] as? String == "queued")
        #expect(output["summary"] is NSNull)
        #expect(output["results_directory"] == nil)
    }
}

struct CancelCommandTests {
    @Test func cancelsAJobWhoseRunnerIsGone() throws {
        let fixture = try Fixture()
        let workspace = try fixture.initializeWorkspace()
        let id = try fixture.createJob(workspace: workspace)

        let output = try fixture.json(["cancel", id.rawValue])

        #expect(output["state"] as? String == "cancelled")
        #expect(output["outcome"] as? String == "cancelled")
        let store = JobStore(paths: fixture.paths)
        let status = try store.readStatus(id, now: fixedNow)
        #expect(status.message == "Cancelled before the runner finished")
        #expect(status.exitCode == 5)
        #expect(store.isCancelRequested(id))
        let result = try #require(try store.readResult(id))
        #expect(result.outcome == .cancelled)
        #expect(result.resultsDirectory.hasSuffix("\(workspace)/results/\(id)"))
    }

    @Test func cancelsAJobWhoseRunnerWasKilledMidway() throws {
        let fixture = try Fixture()
        let workspace = try fixture.initializeWorkspace()
        let id = try fixture.createJob(workspace: workspace)
        let store = JobStore(paths: fixture.paths)
        try store.writeStatus(JobStatus(state: .testing, message: "Testing", updatedAt: fixedNow), for: id)

        let output = try fixture.json(["cancel", id.rawValue])

        #expect(output["state"] as? String == "cancelled")
        #expect(output["outcome"] as? String == "cancelled")
        let status = try store.readStoredStatus(id)
        #expect(status.state == .cancelled)
        #expect(status.exitCode == 5)
        #expect(try store.readResult(id)?.outcome == .cancelled)
    }

    @Test func keepsTheCancelledStatusTheRunnerWroteItself() throws {
        let root = try makeTemporaryDirectory()
        let runnerStatus = JobStatus(
            state: .cancelled, message: "Cancelled by the runner", updatedAt: fixedNow, outcome: .cancelled, exitCode: 5)
        let fixture = try Fixture(root: root, stopJob: { id, _ in
            try JobStore(paths: makeTestPaths(root: root)).writeStatus(runnerStatus, for: id)
        })
        let id = try fixture.createJob()
        try JobStore(paths: fixture.paths).writeStatus(
            JobStatus(state: .testing, message: "Testing", updatedAt: fixedNow), for: id)

        let output = try fixture.json(["cancel", id.rawValue])

        #expect(output["state"] as? String == "cancelled")
        #expect(try JobStore(paths: fixture.paths).readStoredStatus(id).message == "Cancelled by the runner")
        #expect(try JobStore(paths: fixture.paths).readResult(id) == nil)
    }

    @Test func leavesATerminalJobUnchanged() throws {
        let fixture = try Fixture()
        let id = try fixture.createJob()
        try JobStore(paths: fixture.paths).writeStatus(
            JobStatus(state: .finished, message: "Done", updatedAt: fixedNow, outcome: .passed, exitCode: 0),
            for: id)

        let output = try fixture.json(["cancel", id.rawValue])

        #expect(output["state"] as? String == "finished")
        #expect(output["outcome"] as? String == "passed")
        #expect(!JobStore(paths: fixture.paths).isCancelRequested(id))
    }
}

struct OrphanedPackageTestTests {
    private let events: EventLog
    private let desktop: FakeDesktop
    private let fixture: Fixture

    init() throws {
        events = EventLog()
        desktop = FakeDesktop(eventLog: events)
        fixture = try Fixture(desktop: desktop)
    }

    /// Test processes that ignore being asked to quit, one in each of `workspaces`, with pids from 700.
    private func leaveTestProcesses(in workspaces: [String], scratch: String = "DerivedData/SwiftPM") {
        let pids = workspaces.indices.map { Int32(700 + $0) }
        desktop.setProcesses(
            pids.map { RunningProcess(name: "helper", pid: $0, executablePath: "/usr/bin/helper") },
            unquittablePIDs: Set(pids))
        let arguments = zip(pids, workspaces).map { pid, workspace in
            let bundle = fixture.paths.workspaceDirectory(id: workspace).appending(path: "\(scratch)/Tests.xctest")
            return (pid, ["helper", bundle.path(percentEncoded: false)])
        }
        desktop.setLaunchArguments(Dictionary(uniqueKeysWithValues: arguments))
    }

    private func createJob(of kind: TestKind, in workspace: String) throws -> JobID {
        let request = JobRequest(
            workspaceID: workspace, action: .test, platform: .macos, kind: kind, subdir: nil,
            workspaceFile: nil, project: nil, scheme: nil, device: nil, only: [], includePerformance: false,
            client: .ci, lockWaitSeconds: 60, submittedAt: fixedNow)
        return try JobStore(paths: fixture.paths).create(request, now: fixedNow)
    }

    /// A job whose runner, process 700, died and left an xcodebuild in its session, beside one of another session.
    private func leaveDeadRunner() throws -> JobID {
        let id = try createJob(of: .unit, in: try fixture.initializeWorkspace())
        try Data("700".utf8).write(to: runnerPIDFile(of: id))
        leaveBuildProcesses()
        return id
    }

    private func leaveBuildProcesses() {
        desktop.setProcesses([
            RunningProcess(name: "xcodebuild", pid: 801, executablePath: "/usr/bin/xcodebuild", startedAt: 1),
            RunningProcess(name: "xcodebuild", pid: 901, executablePath: "/usr/bin/xcodebuild", startedAt: 1),
        ])
        desktop.setSessionIDs([801: 700, 901: 750])
    }

    private func runnerPIDFile(of id: JobID) -> URL {
        JobStore(paths: fixture.paths).files(for: id).runnerPID
    }

    private var quits: [String] { events.events.filter { $0.hasPrefix("quit") } }

    @Test(arguments: ["reap", "cancel"])
    func stopsWhatIsLeftInTheSessionOfADeadRunnerBeforeTheJobEnds(command: String) throws {
        let id = try leaveDeadRunner()
        let store = JobStore(paths: fixture.paths)
        desktop.setQuitObserver { [events] _ in
            if (try? store.readStoredStatus(id))?.state.isTerminal == true { events.append("job had ended") }
        }

        _ = try fixture.json(command == "reap" ? [command] : [command, id.rawValue])

        #expect(quits == ["quit 801"])
        #expect(!events.events.contains("job had ended"))
    }

    @Test func sweepsADeadRunnerOnce() throws {
        _ = try leaveDeadRunner()
        _ = try fixture.json(["reap"])
        leaveBuildProcesses()

        _ = try fixture.json(["reap"])

        #expect(quits == ["quit 801"])
    }

    @Test func ignoresARunnerIDWrittenBeforeTheLastBoot() throws {
        _ = try leaveDeadRunner()
        desktop.setBootTime(Date().addingTimeInterval(60))

        _ = try fixture.json(["reap"])

        #expect(quits.isEmpty)
    }

    @Test(arguments: ["reap", "cancel"])
    func goesOnPastARunnerIDItCannotRead(command: String) throws {
        let unreadable = try leaveDeadRunner()
        let readable = try leaveDeadRunner()
        let file = runnerPIDFile(of: unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }

        _ = try fixture.json(command == "reap" ? [command] : [command, unreadable.rawValue])

        #expect(quits == (command == "reap" ? ["quit 801"] : []))
        #expect(try JobStore(paths: fixture.paths).readStoredStatus(readable).state.isTerminal == false)
    }

    @Test func reapStopsTheTestProcessesOfAWorkspaceNoJobHolds() throws {
        leaveTestProcesses(in: [try fixture.initializeWorkspace()])

        _ = try fixture.json(["reap"])

        #expect(events.events.contains("force 700"))
    }

    @Test func reapLeavesTheTestProcessesOfAWorkspaceAJobHolds() throws {
        let workspace = try fixture.initializeWorkspace()
        leaveTestProcesses(in: [workspace])
        let lock = LockTable(paths: fixture.paths).workspaceLock(workspaceID: workspace)
        let held = try #require(try LockAcquisition.tryAcquire(lock, holder: nil))
        defer { held.release() }

        _ = try fixture.json(["reap"])

        #expect(!events.events.contains("quit 700"))
    }

    @Test func reapStopsTestProcessesThoughTheSimulatorsCannotBeSwept() throws {
        leaveTestProcesses(in: [try fixture.initializeWorkspace()])
        try FileManager.default.removeItem(at: fixture.root.appending(path: "Devices"))

        #expect(fixture.failureExitCode(["reap"]) != nil)

        #expect(events.events.contains("force 700"))
    }

    @Test func reapContinuesPastAWorkspaceItCannotSweep() throws {
        let unsweepable = "0000000000000000"
        let workspace = try fixture.initializeWorkspace()
        // A folder where the lock file belongs, so that taking the lock fails.
        let lock = LockTable(paths: fixture.paths).workspaceLock(workspaceID: unsweepable)
        try FileManager.default.createDirectory(at: lock.fileURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: fixture.paths.workspaceDirectory(id: unsweepable), withIntermediateDirectories: true)
        leaveTestProcesses(in: [unsweepable, workspace])

        _ = try fixture.json(["reap"])

        #expect(!events.events.contains("quit 700"))
        #expect(events.events.contains("force 701"))
    }

    @Test(arguments: [(TestKind.package, "DerivedData/SwiftPM"), (.hiddenUI, "DerivedData/HiddenUI/build")])
    func cancellingAJobStopsTheTestProcessesOfItsWorkspaceOnly(kind: TestKind, scratch: String) throws {
        let workspace = try fixture.initializeWorkspace()
        leaveTestProcesses(in: [workspace, "0000000000000000"], scratch: scratch)
        let id = try createJob(of: kind, in: workspace)

        _ = try fixture.json(["cancel", id.rawValue])

        #expect(events.events.contains("force 700"))
        #expect(!events.events.contains("quit 701"))
    }
}

/// Stands for the lock a live runner holds.
private final class RunnerLock: @unchecked Sendable {
    private let stateLock = NSLock()
    private var heldLock: HeldLock?

    func hold(_ lock: NamedLock) throws {
        let acquired = try #require(try LockAcquisition.tryAcquire(lock, holder: nil))
        stateLock.withLock { heldLock = acquired }
    }

    func release() {
        stateLock.withLock {
            heldLock?.release()
            heldLock = nil
        }
    }
}

struct CancelWithSIGKILLTests {
    /// Takes the 20 s that `cancel` waits before SIGKILL.
    @Test func killsARunnerThatIgnoresSIGTERMAndThenStopsItsTestProcesses() throws {
        let runnerLock = RunnerLock()
        let events = EventLog()
        let desktop = FakeDesktop(eventLog: events)
        let fixture = try Fixture(
            stopJob: { _, signal in
                events.append("signal \(signal)")
                if signal == SIGKILL { runnerLock.release() }
            }, desktop: desktop)
        let workspace = try fixture.initializeWorkspace()
        let bundle = fixture.paths.workspaceDirectory(id: workspace).appending(path: "DerivedData/SwiftPM/Tests.xctest")
        desktop.setProcesses([RunningProcess(name: "helper", pid: 700, executablePath: "/usr/bin/helper")])
        desktop.setLaunchArguments([700: ["helper", bundle.path(percentEncoded: false)]])
        let request = JobRequest(
            workspaceID: workspace, action: .test, platform: .macos, kind: .package, subdir: nil,
            workspaceFile: nil, project: nil, scheme: nil, device: nil, only: [], includePerformance: false,
            client: .ci, lockWaitSeconds: 60, submittedAt: fixedNow)
        let store = JobStore(paths: fixture.paths)
        let id = try store.create(request, now: fixedNow)
        try runnerLock.hold(store.runnerLock(for: id))

        let output = try fixture.json(["cancel", id.rawValue])

        #expect(output["state"] as? String == "cancelled")
        #expect(events.events == ["signal \(SIGTERM)", "signal \(SIGKILL)", "quit 700"])
    }
}

struct StatusCommandTests {
    @Test func listsTheWaitersOfEachResourceInLineOrder() throws {
        let fixture = try Fixture()
        let store = JobStore(paths: fixture.paths)
        let laterAgentID = try fixture.createJob(client: .agent, submittedAt: fixedNow + 5)
        let ciID = try fixture.createJob(client: .ci, submittedAt: fixedNow + 10)
        let earlierAgentID = try fixture.createJob(client: .agent, submittedAt: fixedNow)
        let otherResourceID = try fixture.createJob(client: .agent, submittedAt: fixedNow)
        var runnerLocks: [HeldLock] = []
        defer { runnerLocks.forEach { $0.release() } }
        for (id, waitedNames) in [
            (laterAgentID, ["sim-slot-1", "sim-slot-2"]), (ciID, ["sim-slot-1", "sim-slot-2"]),
            (earlierAgentID, ["sim-slot-1", "sim-slot-2"]), (otherResourceID, ["build"]),
        ] {
            try store.writeStatus(
                JobStatus(state: .waitingForLock, message: "Waiting", updatedAt: fixedNow, waitingFor: waitedNames),
                for: id)
            runnerLocks.append(try #require(try LockAcquisition.tryAcquire(store.runnerLock(for: id), holder: nil)))
        }

        let resources = try #require(try fixture.json(["status"])["resources"] as? [[String: Any]])

        func waitingJobIDs(of resourceName: String) throws -> [String?] {
            let resource = try #require(resources.first { $0["name"] as? String == resourceName })
            let waiting = try #require(resource["waiting"] as? [[String: Any]])
            return waiting.map { $0["job_id"] as? String }
        }
        let expectedSlotLine = [ciID, earlierAgentID, laterAgentID].map(\.rawValue)
        #expect(try waitingJobIDs(of: "sim-slot-1") == expectedSlotLine)
        #expect(try waitingJobIDs(of: "sim-slot-2") == expectedSlotLine)
        #expect(try waitingJobIDs(of: "build") == [otherResourceID.rawValue])
        #expect(try waitingJobIDs(of: "mac-desktop").isEmpty)
        let slotOne = try #require(resources.first { $0["name"] as? String == "sim-slot-1" })
        let firstWaiting = try #require(slotOne["waiting"] as? [[String: Any]])
        #expect(firstWaiting[0]["client"] as? String == "ci")
        #expect(firstWaiting[0]["submitted_at"] as? String == "2023-11-14T22:13:30Z")
    }

    @Test func listsResourcesHoldersQueuedJobsAndDisk() throws {
        let fixture = try Fixture()
        let queuedID = try fixture.createJob()
        let finishedID = try fixture.createJob()
        try JobStore(paths: fixture.paths).writeStatus(
            JobStatus(state: .finished, message: "Done", updatedAt: fixedNow, outcome: .passed, exitCode: 0),
            for: finishedID)
        let holder = LockHolder(jobID: "job-1", client: .ci, since: fixedNow)
        let held = try #require(
            try LockAcquisition.tryAcquire(LockTable(paths: fixture.paths).lock(for: .build), holder: holder))
        defer { held.release() }

        let output = try fixture.json(["status"])

        let resources = try #require(output["resources"] as? [[String: Any]])
        #expect(resources.map { $0["name"] as? String } == [
            "build", "mac-desktop", "sim-slot-1", "sim-slot-2", "live-slot-1", "live-slot-2", "live-slot-3", "live-slot-4",
            "package-slot-1", "package-slot-2",
            "uitest-slot-1", "uitest-slot-2", "uitest-slot-3", "uitest-slot-4",
            "shared-slot-1", "shared-slot-2", "shared-slot-3", "shared-slot-4",
        ])
        let buildHolder = try #require(resources[0]["holder"] as? [String: Any])
        #expect(buildHolder["job_id"] as? String == "job-1")
        #expect(buildHolder["client"] as? String == "ci")
        #expect(buildHolder["since"] as? String == "2023-11-14T22:13:20Z")
        #expect(resources[1]["holder"] is NSNull)
        let jobs = try #require(output["jobs"] as? [[String: Any]])
        #expect(jobs.map { $0["job_id"] as? String } == [queuedID.rawValue])
        #expect(jobs[0]["state"] as? String == "queued")
        #expect(jobs[0]["workspace_id"] as? String == workspaceID)
        #expect(jobs[0]["action"] as? String == "test")
        #expect(jobs[0]["platform"] as? String == "macos")
        #expect(jobs[0]["kind"] as? String == "unit")
        #expect(jobs[0]["client"] as? String == "ci")
        #expect(jobs[0]["submitted_at"] as? String == "2023-11-14T22:13:20Z")
        #expect((output["disk_free_bytes"] as? Int ?? 0) > 0)
        #expect(output.keys.contains("xcode_version"))
    }

    @Test func reportsWifiSignalWhenAssociated() throws {
        let fixture = try Fixture(wifiStatus: WifiStatus(rssiDbm: -25, noiseDbm: -95, transmitRateMbps: 2401))

        let wifi = try #require(try fixture.json(["status"])["wifi"] as? [String: Any])

        #expect(wifi["rssi_dbm"] as? Int == -25)
        #expect(wifi["noise_dbm"] as? Int == -95)
        #expect(wifi["transmit_rate_mbps"] as? Double == 2401)
    }

    @Test func reportsNullWifiWithoutAssociation() throws {
        let fixture = try Fixture(wifiStatus: nil)

        #expect(try fixture.json(["status"])["wifi"] is NSNull)
    }
    @Test(arguments: [MemoryPressure.normal, .warning, .critical])
    func reportsMemoryPressure(pressure: MemoryPressure) throws {
        let fixture = try Fixture(memoryPressure: pressure)

        #expect(try fixture.json(["status"])["memory_pressure"] as? String == pressure.rawValue)
    }

    @Test func reportsNullMemoryPressureWhenUnreadable() throws {
        let fixture = try Fixture(memoryPressure: nil)

        #expect(try fixture.json(["status"])["memory_pressure"] is NSNull)
    }

    @Test func reportsInternalDiskFreeBytesAndNoStageBytesWithoutStages() throws {
        let fixture = try Fixture()

        let output = try fixture.json(["status"])

        #expect((output["internal_disk_free_bytes"] as? Int ?? 0) > 0)
        #expect(output["stage_bytes"] as? Int == 0)
    }

    @Test func reportsTheAllocatedBytesOfAllStages() throws {
        let fixture = try Fixture()
        let stage = fixture.paths.stageRoot.appending(path: "aaaaaaaaaaaaaaaa", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 100_000).write(to: stage.appending(path: "product"))

        let output = try fixture.json(["status"])

        #expect((output["stage_bytes"] as? Int ?? 0) >= 100_000)
    }
}

struct SimsSetupCommandTests {
    @Test func createsTheGoldensAndPrintsThem() throws {
        let fixture = try Fixture()

        let output = try fixture.json(["sims-setup"])

        #expect(output["device_set"] as? String == fixture.root.appending(path: "Devices").path)
        let goldens = try #require(output["goldens"] as? [[String: Any]])
        #expect(goldens.map { $0["model"] as? String } == ["iPhone 17", "iPad (A16)"])
        #expect(goldens.map { $0["name"] as? String } == ["mac-node golden iPhone 17", "mac-node golden iPad (A16)"])
        #expect(goldens.map { $0["udid"] as? String } == ["GOLDEN-1", "GOLDEN-2"])
        #expect(goldens.allSatisfy { $0["runtime"] as? String == "com.apple.CoreSimulator.SimRuntime.iOS-27-2" })
        #expect(goldens.allSatisfy { $0["change"] as? String == "created" })
    }

    @Test func releasesBothSlotsAfterwards() throws {
        let fixture = try Fixture()

        _ = try fixture.json(["sims-setup"])

        for slot in Resource.simSlots {
            #expect(!LockAcquisition.isHeld(LockTable(paths: fixture.paths).lock(for: slot)))
        }
    }

    @Test func refusesWhileASlotIsInUse() throws {
        let fixture = try Fixture()
        let held = try #require(try LockAcquisition.tryAcquire(LockTable(paths: fixture.paths).lock(for: .simSlot2), holder: nil))
        defer { held.release() }

        let error = #expect(throws: CommandLineError.self) { try fixture.macRun.run(arguments: ["sims-setup"]) }

        #expect(error == .internalFailure("sim-slot-2 is in use; run sims-setup when no iOS test is running"))
        #expect(error?.exitCode == 70)
    }

    @Test func refusesAnOptionOrArgument() throws {
        let fixture = try Fixture()

        #expect(fixture.failureExitCode(["sims-setup", "--device", "iphone"]) == 64)
        #expect(fixture.failureExitCode(["sims-setup", "extra"]) == 64)
    }
}
