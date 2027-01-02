import Foundation
import LiveCopyCore
import Testing

@testable import MacRunCore

private let appJobText = "20261214-093000-a1b2c3"
private let sessionText = "20261214-093000-d4e5f6"
private let now = Date(timeIntervalSince1970: 1_700_000_000)

// MARK: Parsing

struct SessionCommandParsingTests {
    private func parse(_ arguments: [String]) throws -> Command {
        try CommandParser.parse(arguments, now: now)
    }

    private func failureExitCode(_ arguments: [String]) -> Int32? {
        do {
            _ = try parse(arguments)
            return nil
        } catch let error as CommandLineError {
            return error.exitCode
        } catch {
            return nil
        }
    }

    @Test func parsesASessionStartWithDefaults() throws {
        let command = try parse(["session-start", "--target", "mac", "--app-job", appJobText])

        let appJob = try #require(JobID(validating: appJobText))
        #expect(command == .sessionStart(SessionStartRequest(target: .mac, appJob: appJob, device: nil, driver: .xctest, client: .agent)))
    }

    @Test(arguments: [SessionDriver.xctest, .macui])
    func parsesTheDriverOfAMacSession(driver: SessionDriver) throws {
        let command = try parse(["session-start", "--target", "mac", "--app-job", appJobText, "--driver", driver.rawValue])

        let appJob = try #require(JobID(validating: appJobText))
        #expect(command == .sessionStart(SessionStartRequest(target: .mac, appJob: appJob, device: nil, driver: driver, client: .agent)))
    }

    @Test func sessionStartRejectsADriverForIOSAndUnknownDrivers() {
        #expect(failureExitCode(["session-start", "--target", "ios", "--app-job", appJobText, "--driver", "macui"]) == 65)
        #expect(failureExitCode(["session-start", "--target", "ios", "--app-job", appJobText, "--driver", "xctest"]) == 65)
        #expect(failureExitCode(["session-start", "--target", "mac", "--app-job", appJobText, "--driver", "robot"]) == 65)
    }

    @Test func parsesAnIOSSessionStartWithDeviceAndClient() throws {
        let command = try parse(
            ["session-start", "--target", "ios", "--app-job", appJobText, "--device", "iPhone 17", "--client", "ci"])

        let appJob = try #require(JobID(validating: appJobText))
        #expect(command == .sessionStart(SessionStartRequest(target: .ios, appJob: appJob, device: "iPhone 17", driver: nil, client: .ci)))
    }

    @Test func sessionStartNeedsATargetAndAnAppJob() {
        #expect(failureExitCode(["session-start", "--app-job", appJobText]) == 64)
        #expect(failureExitCode(["session-start", "--target", "mac"]) == 64)
    }

    @Test func sessionStartRejectsBadValues() {
        #expect(failureExitCode(["session-start", "--target", "tvos", "--app-job", appJobText]) == 65)
        #expect(failureExitCode(["session-start", "--target", "mac", "--app-job", "nope"]) == 65)
        #expect(failureExitCode(["session-start", "--target", "mac", "--app-job", "-x"]) == 65)
        #expect(failureExitCode(["session-start", "--target", "ios", "--app-job", appJobText, "--device", "-x"]) == 65)
        #expect(failureExitCode(["session-start", "--target", "ios", "--app-job", appJobText, "--client", "robot"]) == 65)
    }

    @Test func sessionStartRejectsADeviceForMac() {
        #expect(failureExitCode(["session-start", "--target", "mac", "--app-job", appJobText, "--device", "iphone"]) == 65)
    }

    @Test func sessionStartRejectsUnknownOptionsAndRepeats() {
        #expect(failureExitCode(["session-start", "--target", "mac", "--app-job", appJobText, "--bogus", "x"]) == 64)
        #expect(failureExitCode(["session-start", "--target", "mac", "--target", "ios", "--app-job", appJobText]) == 64)
    }

    @Test func parsesSessionWithAndWithoutAWait() throws {
        let id = try #require(SessionID(validating: sessionText))

        #expect(try parse(["session", sessionText]) == .session(SessionQuery(id: id, waitSeconds: 0)))
        #expect(try parse(["session", sessionText, "--wait-seconds", "60"]) == .session(SessionQuery(id: id, waitSeconds: 60)))
    }

    @Test func sessionRejectsABadWaitAndABadId() {
        #expect(failureExitCode(["session", sessionText, "--wait-seconds", "61"]) == 65)
        #expect(failureExitCode(["session", sessionText, "--wait-seconds", "-1"]) == 65)
        #expect(failureExitCode(["session", "nope"]) == 65)
        #expect(failureExitCode(["session"]) == 64)
        #expect(failureExitCode(["session", appJobText, sessionText]) == 64)
    }

    @Test func parsesSessionEndAndRunSession() throws {
        let id = try #require(SessionID(validating: sessionText))

        #expect(try parse(["session-end", sessionText]) == .sessionEnd(id))
        #expect(try parse(["run-session", sessionText]) == .runSession(id))
        #expect(failureExitCode(["session-end", "../x"]) == 65)
        #expect(failureExitCode(["run-session"]) == 64)
    }

    @Test(arguments: ["session-start", "session", "session-end", "run-session"])
    func everySessionSubcommandHasUsageText(subcommand: String) throws {
        guard case .help(let usage) = try parse([subcommand, "--help"]) else {
            Issue.record("expected help")
            return
        }
        #expect(usage.hasPrefix("usage: mac-run \(subcommand)"))
    }

    @Test func theGeneralUsageListsTheUserFacingSessionSubcommands() throws {
        guard case .help(let usage) = try parse(["--help"]) else {
            Issue.record("expected help")
            return
        }
        #expect(usage.contains("session-start"))
        #expect(usage.contains("session-end"))
        #expect(!usage.contains("run-session"))
    }

    @Test func busyAndRefusedHaveTheirOwnExitCodes() {
        #expect(CommandLineError.busy("x").exitCode == 75)
        #expect(CommandLineError.refused("x").exitCode == 77)
        #expect(CommandLineError.busy("a line").description == "a line")
    }
}

// MARK: Commands

private final class SessionLaunchRecorder: @unchecked Sendable {
    private let stateLock = NSLock()
    private var launchedIDs: [SessionID] = []
    private var stoppedSignals: [Int32] = []
    var launchError: (any Error)?
    var onStop: (@Sendable (SessionID) -> Void)?

    var launched: [SessionID] { stateLock.withLock { launchedIDs } }
    var signals: [Int32] { stateLock.withLock { stoppedSignals } }

    func launch(_ id: SessionID) throws {
        if let launchError { throw launchError }
        stateLock.withLock { launchedIDs.append(id) }
    }

    func stop(_ id: SessionID, signal: Int32) {
        stateLock.withLock { stoppedSignals.append(signal) }
        onStop?(id)
    }
}

private struct SessionCommandFixture {
    let environment: SessionTestEnvironment
    let recorder = SessionLaunchRecorder()
    let macRun: MacRun
    let workspace: WorkspaceID

    init() throws {
        let environment = try SessionTestEnvironment()
        self.environment = environment
        let recorder = recorder
        let clock = environment.clock
        macRun = MacRun(
            paths: environment.paths, clock: { clock.now },
            jobLaunching: JobLaunching(launch: { _ in }, stop: { _, _ in }),
            sessionLaunching: SessionLaunching(launch: { try recorder.launch($0) }, stop: { recorder.stop($0, signal: $1) }),
            executableDirectory: { environment.executableDirectory },
            readWifiStatus: { nil }, readMemoryPressure: { nil },
            simulatorPoolConfiguration: environment.poolConfiguration, tools: environment.tools,
            desktop: environment.desktop.preparation)
        workspace = try WorkspaceStore(paths: environment.paths).initialize(
            sourcePath: "/home/agent/app", branch: nil, now: now)
    }

    var jobStore: JobStore { JobStore(paths: environment.paths) }

    func json(_ arguments: [String]) throws -> [String: Any] {
        guard case .output(let text) = try macRun.run(arguments: arguments) else {
            throw CommandLineError.internalFailure("command did not print JSON")
        }
        return try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func failure(_ arguments: [String]) -> CommandLineError? {
        do {
            _ = try macRun.run(arguments: arguments)
            return nil
        } catch {
            return error
        }
    }

    /// A finished job of the given kind, plus the app it built when `builtApp` is true.
    func makeJob(
        action: JobAction = .build, platform: Platform = .macos, kind: TestKind? = nil, scheme: String? = nil,
        state: JobState = .finished, outcome: JobOutcome? = .passed, builtApp: Bool = true
    ) throws -> JobID {
        let request = JobRequest(
            workspaceID: workspace.rawValue, action: action, platform: platform, kind: kind, subdir: nil,
            workspaceFile: nil, project: nil, scheme: scheme, device: nil, only: [], includePerformance: false,
            client: .agent, lockWaitSeconds: 60, submittedAt: now)
        let id = try jobStore.create(request, now: now)
        try jobStore.writeStatus(
            JobStatus(state: state, message: "done", updatedAt: now, outcome: outcome, exitCode: outcome?.exitCode), for: id)
        if builtApp { try makeApp(platform: platform) }
        return id
    }

    func makeApp(platform: Platform) throws {
        let derivedData = WorkspaceStore(paths: environment.paths).layout(for: workspace).derivedDataDirectory
        let app = BuiltAppLocation.productsDirectory(derivedData: derivedData, platform: platform)
            .appending(path: "Fixture.app", directoryHint: .isDirectory)
        let plistURL = BuiltAppLocation.infoPlistURL(ofApp: app, platform: platform)
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist = ["CFBundleIdentifier": "dev.macnode.fixture", "CFBundleExecutable": "Fixture"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: plistURL)
    }

    func makeSession(target: SessionTarget = .mac, state: SessionState, reason: SessionEndReason? = nil) throws -> SessionID {
        let id = try environment.createSession(target: target)
        var status = try environment.store.readStoredStatus(id)
        status.state = state
        status.endReason = reason
        try environment.store.writeStatus(status, for: id)
        return id
    }
}

struct SessionStartCommandTests {
    @Test func startsASessionForThePassedBuildAndReturnsAtOnce() throws {
        let fixture = try SessionCommandFixture()
        let job = try fixture.makeJob()

        let output = try fixture.json(["session-start", "--target", "mac", "--app-job", job.rawValue])

        let idText = try #require(output["session_id"] as? String)
        let id = try #require(SessionID(validating: idText))
        #expect(output["state"] as? String == "starting")
        #expect(output["target"] as? String == "mac")
        #expect(fixture.recorder.launched == [id])
        let status = try fixture.environment.store.readStoredStatus(id)
        #expect(status.state == .starting)
        #expect(status.app.bundleID == "dev.macnode.fixture")
        #expect(status.app.executableName == "Fixture")
        #expect(status.app.path.hasSuffix("/DerivedData/Build/Products/Debug/Fixture.app"))
        let request = try fixture.environment.store.readRequest(id)
        #expect(request.appJobID == job.rawValue)
        #expect(request.client == .agent)
        #expect(request.driver == .xctest)
    }

    @Test func startsAMacSessionWithTheMacUIDriverWhenAsked() throws {
        let fixture = try SessionCommandFixture()
        let job = try fixture.makeJob()

        let output = try fixture.json(["session-start", "--target", "mac", "--app-job", job.rawValue, "--driver", "macui"])

        let idText = try #require(output["session_id"] as? String)
        let id = try #require(SessionID(validating: idText))
        #expect(try fixture.environment.store.readRequest(id).driver == .macui)
        let shown = try fixture.json(["session", id.rawValue])
        #expect(shown["driver"] as? String == "macui")
    }

    @Test func aSessionWhoseRequestHasNoDriverShowsNone() throws {
        let fixture = try SessionCommandFixture()
        let id = try fixture.environment.createSession(target: .ios, device: "iphone")

        let shown = try fixture.json(["session", id.rawValue])

        #expect(shown["driver"] == nil)
    }

    @Test func startsAnIOSSessionWithTheDeviceAndClient() throws {
        let fixture = try SessionCommandFixture()
        let job = try fixture.makeJob(platform: .iosSimulator)

        let output = try fixture.json(
            ["session-start", "--target", "ios", "--app-job", job.rawValue, "--device", "ipad", "--client", "ci"])

        let idText = try #require(output["session_id"] as? String)
        let id = try #require(SessionID(validating: idText))
        let request = try fixture.environment.store.readRequest(id)
        #expect(request.device == "ipad")
        #expect(request.client == .ci)
        #expect(try fixture.environment.store.readStoredStatus(id).app.path.contains("Debug-iphonesimulator"))
    }

    @Test func refusesKeyboardNavigationForALightCopy() throws {
        let fixture = try SessionCommandFixture()
        let job = try fixture.makeJob(platform: .macCatalyst)

        let error = fixture.failure(
            ["session-start", "--target", "live", "--app-job", job.rawValue, "--keyboard-navigation", "true"])

        #expect(error?.exitCode == 65)
        #expect(fixture.recorder.launched.isEmpty)
    }

    @Test(arguments: [JobOutcome.passed, .testsFailed])
    func acceptsATestJobThatPassedOrWhoseTestsFailed(outcome: JobOutcome) throws {
        let fixture = try SessionCommandFixture()
        let job = try fixture.makeJob(action: .test, kind: .ui, outcome: outcome)

        _ = try fixture.json(["session-start", "--target", "mac", "--app-job", job.rawValue])

        #expect(fixture.recorder.launched.count == 1)
    }

    @Test func rejectsFailedTestsOfABuildJobAndOtherOutcomes() throws {
        let fixture = try SessionCommandFixture()
        let buildThatFailedTests = try fixture.makeJob(action: .build, outcome: .testsFailed)
        let failedBuild = try fixture.makeJob(outcome: .buildFailed)
        let cancelled = try fixture.makeJob(state: .cancelled, outcome: .cancelled)

        for job in [buildThatFailedTests, failedBuild, cancelled] {
            let error = fixture.failure(["session-start", "--target", "mac", "--app-job", job.rawValue])
            #expect(error?.exitCode == 65)
            #expect(error?.description.contains("ended with outcome") == true)
        }
        #expect(fixture.recorder.launched.isEmpty)
    }

    @Test func rejectsAPackageTestJobEvenWhenItPassed() throws {
        let fixture = try SessionCommandFixture()
        let job = try fixture.makeJob(action: .test, kind: .package)

        let error = fixture.failure(["session-start", "--target", "mac", "--app-job", job.rawValue])

        #expect(error?.exitCode == 65)
        #expect(error?.description.contains("package test job") == true)
    }

    @Test func rejectsAJobThatHasNotFinished() throws {
        let fixture = try SessionCommandFixture()
        let job = try fixture.makeJob(state: .building, outcome: nil)
        let lock = try #require(try LockAcquisition.tryAcquire(fixture.jobStore.runnerLock(for: job), holder: nil))
        defer { lock.release() }

        let error = fixture.failure(["session-start", "--target", "mac", "--app-job", job.rawValue])

        #expect(error?.exitCode == 65)
        #expect(error?.description.contains("has not finished") == true)
    }

    @Test func rejectsAPlatformThatDoesNotMatchTheTarget() throws {
        let fixture = try SessionCommandFixture()
        let macJob = try fixture.makeJob(platform: .macos)
        let iosJob = try fixture.makeJob(platform: .iosSimulator)

        let iosOnMacJob = fixture.failure(["session-start", "--target", "ios", "--app-job", macJob.rawValue])
        let macOnIOSJob = fixture.failure(["session-start", "--target", "mac", "--app-job", iosJob.rawValue])

        #expect(iosOnMacJob?.description.contains("ran on macos, but --target ios needs ios-sim") == true)
        #expect(macOnIOSJob?.description.contains("ran on ios-sim, but --target mac needs macos") == true)
    }

    @Test func onlyALiveSessionTakesAMacCatalystBuild() throws {
        let fixture = try SessionCommandFixture()
        let job = try fixture.makeJob(platform: .macCatalyst)
        let request = try fixture.jobStore.readRequest(job)
        let status = try fixture.jobStore.readStatus(job, now: Date())

        #expect(MacRun.appJobProblem(job, status: status, request: request, target: .live) == nil)
        #expect(MacRun.appJobProblem(job, status: status, request: request, target: .mac)?
            .contains("ran on mac-catalyst, but --target mac needs macos") == true)
    }

    @Test func rejectsAnUnknownJob() throws {
        let fixture = try SessionCommandFixture()

        let error = fixture.failure(["session-start", "--target", "mac", "--app-job", "20250101-000000-aaaaaa"])

        #expect(error?.exitCode == 65)
        #expect(error?.description == "Job 20250101-000000-aaaaaa does not exist")
    }

    @Test func asksForABuildWhenTheJobLeftNoApp() throws {
        let fixture = try SessionCommandFixture()
        let job = try fixture.makeJob(builtApp: false)

        let error = fixture.failure(["session-start", "--target", "mac", "--app-job", job.rawValue])

        #expect(error?.exitCode == 65)
        #expect(error?.description.contains("build it with mac_build first") == true)
        #expect(fixture.recorder.launched.isEmpty)
    }

    @Test func marksTheSessionAsStartFailedWhenTheKeeperCannotBeStarted() throws {
        let fixture = try SessionCommandFixture()
        let job = try fixture.makeJob()
        fixture.recorder.launchError = DetachedProcessError.spawnFailed(executablePath: "/x/mac-run", errorCode: ENOENT)

        let error = fixture.failure(["session-start", "--target", "mac", "--app-job", job.rawValue])

        #expect(error?.exitCode == 70)
        let id = try #require(try fixture.environment.store.listSessionIDs().first)
        let status = try fixture.environment.store.readStoredStatus(id)
        #expect(status.state == .ended)
        #expect(status.endReason == .startFailed)
        #expect(status.message.contains("Could not start the session keeper"))
    }

    @Test func isRefusedAsBusyWhileDrainingAndCreatesNoSession() throws {
        let fixture = try SessionCommandFixture()
        let job = try fixture.makeJob()
        _ = try fixture.json(["drain"])

        let error = fixture.failure(["session-start", "--target", "mac", "--app-job", job.rawValue])

        #expect(error?.exitCode == 75)
        #expect(error?.description == "The Mac is draining for maintenance; run 'mac-test drain --resume' when done")
        #expect(try fixture.environment.store.listSessionIDs().isEmpty)
        #expect(fixture.recorder.launched.isEmpty)
    }

    @Test func sweepsDeadSessionsBeforeCreatingTheNewOne() throws {
        let fixture = try SessionCommandFixture()
        let job = try fixture.makeJob()
        let dead = try fixture.makeSession(state: .active)

        _ = try fixture.json(["session-start", "--target", "mac", "--app-job", job.rawValue])

        let status = try fixture.environment.store.readStoredStatus(dead)
        #expect(status.state == .ended)
        #expect(status.endReason == .keeperDied)
    }
}

struct ReapCommandTests {
    @Test func endsTheSessionsWhoseKeeperDiedAndLeavesTheOthers() throws {
        let fixture = try SessionCommandFixture()
        let dead = try fixture.makeSession(state: .active)
        let alreadyEnded = try fixture.makeSession(state: .ended, reason: .endedByClient)

        let output = try fixture.json(["reap"])

        #expect(output["sessions_ended"] as? [String] == [dead.rawValue])
        #expect(output["simulator_copies_removed"] as? [String] == [])
        #expect(try fixture.environment.store.readStoredStatus(dead).endReason == .keeperDied)
        #expect(try fixture.environment.store.readStoredStatus(alreadyEnded).endReason == .endedByClient)
    }

}

struct DrainSessionCommandTests {
    @Test func listsActiveSessionsAndIsNotSafeToRestart() throws {
        let fixture = try SessionCommandFixture()
        let starting = try fixture.makeSession(state: .starting)

        let output = try fixture.json(["drain"])

        #expect(output["active_sessions"] as? [String] == [starting.rawValue])
        #expect(output["safe_to_restart"] as? Bool == false)
    }
}

struct SessionShowAndEndCommandTests {
    @Test func showsTheStateWithLastActivity() throws {
        let fixture = try SessionCommandFixture()
        let id = try fixture.makeSession(state: .starting)
        try fixture.environment.store.touchActivity(id, now: now.addingTimeInterval(7))

        let output = try fixture.json(["session", id.rawValue])

        #expect(output["session_id"] as? String == id.rawValue)
        #expect(output["state"] as? String == "starting")
        #expect(output["target"] as? String == "mac")
        #expect(output["last_activity_at"] as? String == "2023-11-14T22:13:27Z")
        let app = try #require(output["app"] as? [String: Any])
        #expect(app["bundle_id"] as? String == "dev.macnode.fixture")
        #expect(output["end_reason"] == nil)
    }

    @Test func aSessionCallOnAWaitingSessionKeepsItsPlace() throws {
        let fixture = try SessionCommandFixture()
        let keeperLock = try fixture.environment.addWaitingSession(sessionText, waitingFor: ["mac-desktop"])
        defer { keeperLock.release() }
        let id = try #require(SessionID(validating: sessionText))
        fixture.environment.clock.advance(by: 50)

        let output = try fixture.json(["session", sessionText])

        #expect(output["state"] as? String == "waiting")
        #expect(output["waiting_for"] as? [String] == ["mac-desktop"])
        #expect(fixture.environment.store.readLastActivity(of: id) == fixture.environment.clock.now)
    }

    @Test func aSessionCallOnAnActiveSessionIsNotActivity() throws {
        let fixture = try SessionCommandFixture()
        let id = try fixture.makeSession(state: .active)
        let keeperLock = try #require(try LockAcquisition.tryAcquire(fixture.environment.store.sessionLock(for: id), holder: nil))
        defer { keeperLock.release() }
        try fixture.environment.store.touchActivity(id, now: fixture.environment.clock.now)
        let lastActivity = fixture.environment.clock.now
        fixture.environment.clock.advance(by: 50)

        _ = try fixture.json(["session", id.rawValue])

        #expect(fixture.environment.store.readLastActivity(of: id) == lastActivity)
    }

    @Test func lastActivityDefaultsToTheStartTime() throws {
        let fixture = try SessionCommandFixture()
        let id = try fixture.makeSession(state: .starting)

        #expect(try fixture.json(["session", id.rawValue])["last_activity_at"] as? String == "2023-11-14T22:13:20Z")
    }

    @Test func reportsADeadKeepersSessionAsEnded() throws {
        let fixture = try SessionCommandFixture()
        let id = try fixture.makeSession(state: .active)

        let output = try fixture.json(["session", id.rawValue])

        #expect(output["state"] as? String == "ended")
        #expect(output["end_reason"] as? String == "keeper_died")
    }

    @Test func returnsAtOnceForAnEndedSessionEvenWithAWait() throws {
        let fixture = try SessionCommandFixture()
        let id = try fixture.makeSession(state: .ended, reason: .idle)
        let started = Date()

        let output = try fixture.json(["session", id.rawValue, "--wait-seconds", "30"])

        #expect(output["end_reason"] as? String == "idle")
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func anUnknownSessionIsInvalidInput() throws {
        let fixture = try SessionCommandFixture()

        let error = fixture.failure(["session", sessionText])

        #expect(error == .invalidInput("Session \(sessionText) does not exist"))
    }

    @Test func endingAnEndedSessionReturnsItUnchanged() throws {
        let fixture = try SessionCommandFixture()
        let id = try fixture.makeSession(state: .ended, reason: .idle)

        let output = try fixture.json(["session-end", id.rawValue])

        #expect(output["state"] as? String == "ended")
        #expect(output["end_reason"] as? String == "idle")
        #expect(!fixture.environment.store.isEndRequested(id))
        #expect(fixture.recorder.signals.isEmpty)
    }

    @Test func endRequestsTheKeeperAndReturnsItsFinalState() throws {
        let fixture = try SessionCommandFixture()
        let id = try fixture.makeSession(state: .active)
        let keeperLock = try #require(try LockAcquisition.tryAcquire(fixture.environment.store.sessionLock(for: id), holder: nil))
        let store = fixture.environment.store
        fixture.recorder.onStop = { stoppedID in
            var status = try? store.readStoredStatus(stoppedID)
            status?.state = .ended
            status?.endReason = .endedByClient
            if let status { try? store.writeStatus(status, for: stoppedID) }
            keeperLock.release()
        }

        let output = try fixture.json(["session-end", id.rawValue])

        #expect(store.isEndRequested(id))
        #expect(fixture.recorder.signals == [SIGTERM])
        #expect(output["state"] as? String == "ended")
        #expect(output["end_reason"] as? String == "ended_by_client")
    }

    @Test func writesKeeperDiedWhenTheKeeperIsGone() throws {
        let fixture = try SessionCommandFixture()
        let id = try fixture.makeSession(state: .active)

        let output = try fixture.json(["session-end", id.rawValue])

        #expect(output["state"] as? String == "ended")
        #expect(output["end_reason"] as? String == "keeper_died")
        #expect(try fixture.environment.store.readStoredStatus(id).endReason == .keeperDied)
    }
}

struct SessionStatusCommandTests {
    @Test func statusListsOnlyNonEndedSessionsOldestFirst() throws {
        let fixture = try SessionCommandFixture()
        let starting = try fixture.makeSession(state: .starting)
        let startingKeeperLock = try #require(try LockAcquisition.tryAcquire(fixture.environment.store.sessionLock(for: starting), holder: nil))
        defer { startingKeeperLock.release() }
        fixture.environment.clock.advance(by: 100)
        let activeID = try fixture.makeSession(target: .ios, state: .active)
        let keeperLock = try #require(try LockAcquisition.tryAcquire(fixture.environment.store.sessionLock(for: activeID), holder: nil))
        defer { keeperLock.release() }
        _ = try fixture.makeSession(state: .ended, reason: .idle)
        _ = try fixture.makeSession(state: .active)  // its keeper is gone

        let output = try fixture.json(["status"])

        let sessions = try #require(output["sessions"] as? [[String: Any]])
        #expect(sessions.map { $0["session_id"] as? String } == [starting.rawValue, activeID.rawValue])
        #expect(sessions[0]["target"] as? String == "mac")
        #expect(sessions[0]["state"] as? String == "starting")
        #expect(sessions[0]["app_bundle_id"] as? String == "dev.macnode.fixture")
        #expect(sessions[0]["started_at"] as? String == "2023-11-14T22:13:20Z")
        #expect(sessions[0]["last_activity_at"] as? String == "2023-11-14T22:13:20Z")
        #expect(sessions[0]["message"] as? String == "Starting")
        #expect(sessions[0]["resource"] == nil)
        #expect(sessions[1]["target"] as? String == "ios")
    }

    @Test func statusListsAWaitingSessionAndTheWaitersOfItsResource() throws {
        let fixture = try SessionCommandFixture()
        let keeperLock = try fixture.environment.addWaitingSession(sessionText, client: .ci, waitingFor: ["mac-desktop"])
        defer { keeperLock.release() }

        let output = try fixture.json(["status"])

        let sessions = try #require(output["sessions"] as? [[String: Any]])
        #expect(sessions.map { $0["state"] as? String } == ["waiting"])
        let resources = try #require(output["resources"] as? [[String: Any]])
        let macDesktop = try #require(resources.first { $0["name"] as? String == "mac-desktop" })
        let waiting = try #require(macDesktop["waiting"] as? [[String: Any]])
        #expect(waiting.map { $0["session_id"] as? String } == [sessionText])
        #expect(waiting.map { $0["job_id"] as? String } == [nil])
        #expect(waiting.map { $0["client"] as? String } == ["ci"])
    }

    @Test func statusHasAnEmptySessionsListWithoutSessions() throws {
        let fixture = try SessionCommandFixture()

        let output = try fixture.json(["status"])

        #expect((output["sessions"] as? [Any])?.isEmpty == true)
    }

    @Test func statusShowsASessionAsTheHolderOfItsResource() throws {
        let fixture = try SessionCommandFixture()
        let holder = LockHolder(sessionID: sessionText, client: .agent, since: now)
        let held = try fixture.environment.holdResource(.macDesktop, as: holder)
        defer { held.release() }

        let resources = try #require(try fixture.json(["status"])["resources"] as? [[String: Any]])

        let macDesktop = try #require(resources.first { $0["name"] as? String == "mac-desktop" })
        let holderJSON = try #require(macDesktop["holder"] as? [String: Any])
        #expect(holderJSON["session_id"] as? String == sessionText)
        #expect(holderJSON["job_id"] == nil)
    }

    @Test func aJobWaitingForMacDesktopNamesTheSessionHolder() {
        let holder = LockHolder(sessionID: sessionText, client: .agent, since: now)

        let candidates = [NamedLock(name: "mac-desktop", fileURL: URL(filePath: "/unused"))]
        let place = WaitingPlace(position: 1, waiterDirectlyAhead: nil, firstCandidateHolder: holder)

        let message = place.waitingMessage(for: candidates)

        #expect(message.hasPrefix("Waiting for mac-desktop: 1st in line; held by agent session \(sessionText) since "))
    }
}

struct SessionLauncherTests {
    @Test func startsTheKeeperDetachedAndRecordsItsPid() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(paths: makeTestPaths(root: root))
        let request = SessionRequest(target: .mac, appJobID: appJobText, device: nil, driver: .macui, client: .agent, submittedAt: now)
        let id = try store.create(request, app: sessionTestApp, now: now)
        let argumentsFile = root.appending(path: "arguments.txt")
        let script = root.appending(path: "fake-mac-run.sh")
        try "#!/bin/sh\necho \"$@\" > '\(argumentsFile.path)'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        try SessionLauncher(store: store).launch(id, executablePath: script.path)

        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: argumentsFile.path), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        #expect(try String(contentsOf: argumentsFile, encoding: .utf8) == "run-session \(id)\n")
        let pidText = try String(contentsOf: store.files(for: id).keeperPID, encoding: .utf8)
        #expect(Int32(pidText) != nil)
    }

    @Test func doesNotSignalAKeeperThatHoldsNoLock() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(paths: makeTestPaths(root: root))
        let request = SessionRequest(target: .mac, appJobID: appJobText, device: nil, driver: .macui, client: .agent, submittedAt: now)
        let id = try store.create(request, app: sessionTestApp, now: now)
        try Data(String(getpid()).utf8).write(to: store.files(for: id).keeperPID)

        #expect(try SessionLauncher(store: store).stop(id, signal: SIGTERM) == false)
    }

    @Test func failsToLaunchAMissingExecutable() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(paths: makeTestPaths(root: root))
        let request = SessionRequest(target: .mac, appJobID: appJobText, device: nil, driver: .macui, client: .agent, submittedAt: now)
        let id = try store.create(request, app: sessionTestApp, now: now)

        #expect(throws: DetachedProcessError.self) {
            try SessionLauncher(store: store).launch(id, executablePath: root.appending(path: "missing").path)
        }
    }
}
