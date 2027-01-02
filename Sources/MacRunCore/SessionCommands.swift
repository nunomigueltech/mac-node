import Foundation
import XCDriverCore

extension MacRun {
    static let sessionPollSeconds: TimeInterval = 0.5
    static let sessionEndWaitSeconds: TimeInterval = 25

    // MARK: session-start

    func startSession(_ start: SessionStartRequest) throws -> SessionStartOutput {
        try refuseWhileDraining()
        let app = try locateApp(of: start)
        if start.target == .live { try requireLiveSupport(for: app) }
        if start.isKeyboardNavigationOn == true { try refuseKeyboardNavigationInLightCopy(of: start.appJob) }
        try makeDeadSessionSweeper().sweepAll()

        let request = SessionRequest(
            target: start.target, appJobID: start.appJob.rawValue, device: start.device, driver: start.driver,
            fixture: start.fixture, isKeyboardNavigationOn: start.isKeyboardNavigationOn, client: start.client,
            submittedAt: clock())
        let sessionApp = SessionApp(path: app.path, bundleID: app.bundleID, executableName: app.executableName)
        let id = try sessionStore.create(request, app: sessionApp, now: clock())
        do {
            try sessionLaunching.launch(id)
        } catch {
            let failure = "Could not start the session keeper: \(describeForUser(error))"
            try endWithoutKeeper(id, reason: .startFailed, message: failure)
            throw CommandLineError.internalFailure("Could not start session \(id): \(describeForUser(error))")
        }
        return SessionStartOutput(sessionID: id.rawValue, state: .starting, target: start.target)
    }

    /// Until mac-node is installed, a record of a live session in the production folder stops every job.
    static func requireDevelopmentRoot(_ paths: MacTestPaths) throws {
        guard paths.root != MacTestPaths.production.root else {
            throw CommandLineError.refused(
                "A development build of mac-run starts live apps only on a development root; set \(MacTestPaths.developmentRootVariable)")
        }
    }

    /// Only an app that knows the fixture and clean store arguments may run as a hidden copy: without them it would
    /// open the owner's library.
    private func requireLiveSupport(for app: BuiltApp) throws {
        #if DEBUG
            try Self.requireDevelopmentRoot(paths)
        #endif
        guard LiveCopy.supportsLive(app.bundleID) else {
            throw CommandLineError.invalidInput(
                "--target live supports only \(LiveCopy.supportedBundleID) and its trial builds "
                    + "(\(LiveCopy.supportedBundleID).trial.<name>), and this job built \(app.bundleID)")
        }
    }

    /// A Mac Catalyst build runs as a light iPhone copy, whose keys do not move the focus.
    func refuseKeyboardNavigationInLightCopy(of appJob: JobID) throws {
        guard try jobStore.readRequest(appJob).platform != .macCatalyst else {
            throw CommandLineError.invalidInput(KeyboardNavigation.lightCopyMessage)
        }
    }

    /// Checks that the job can provide an app for the target, then finds the app it built.
    private func locateApp(of start: SessionStartRequest) throws -> BuiltApp {
        let status = try jobStore.readStatus(start.appJob, now: clock())
        let jobRequest = try jobStore.readRequest(start.appJob)
        if let problem = Self.appJobProblem(start.appJob, status: status, request: jobRequest, target: start.target) {
            throw CommandLineError.invalidInput(problem)
        }
        guard let workspace = WorkspaceID(validating: jobRequest.workspaceID) else {
            throw CommandLineError.invalidInput(
                "Job \(start.appJob) names workspace \"\(jobRequest.workspaceID)\", which is not a valid workspace id")
        }
        return try BuiltAppLocation.locate(
            derivedData: workspaceStore.layout(for: workspace).derivedDataDirectory,
            platform: jobRequest.platform, scheme: jobRequest.scheme)
    }

    /// Why the job cannot provide the app of a session for `target`, or nil when it can.
    static func appJobProblem(
        _ id: JobID, status: JobStatus, request: JobRequest, target: SessionTarget
    ) -> String? {
        guard status.state.isTerminal else {
            return "App job \(id) has not finished (\(status.state.rawValue)); wait for it to pass"
        }
        if request.action == .test && request.kind == .package {
            return "App job \(id) is a package test job, which builds no app; use a build job or a unit, ui or all test job"
        }
        let areTestsAllowedToFail = request.action == .test
        switch status.outcome {
        case .passed?: break
        case .testsFailed? where areTestsAllowedToFail: break
        default:
            let outcome = status.outcome?.rawValue ?? "none"
            return "App job \(id) ended with outcome \(outcome); a session needs a job that passed, "
                + "or a unit, ui or all test job whose tests failed"
        }
        guard target.appPlatforms.contains(request.platform) else {
            return "App job \(id) ran on \(request.platform.rawValue), but --target \(target.rawValue) "
                + "needs \(target.appPlatforms.map(\.rawValue).joined(separator: " or "))"
        }
        return nil
    }

    // MARK: Dead sessions

    func makeDeadSessionSweeper() throws -> DeadSessionSweeper {
        DeadSessionSweeper(
            store: sessionStore, appControl: try makeAppControl(), now: clock,
            observeProcess: ProcessObserver.observe, report: { reportOnStandardError("mac-run: \($0)") })
    }

    /// Used when no keeper will ever write the end of the session.
    private func endWithoutKeeper(_ id: SessionID, reason: SessionEndReason, message: String) throws {
        var status = try sessionStore.readStoredStatus(id)
        status.state = .ended
        status.endReason = reason
        status.message = message
        status.updatedAt = clock()
        try sessionStore.writeStatus(status, for: id)
    }

    // MARK: session

    func showSession(_ query: SessionQuery) throws -> SessionOutput {
        var status = try readStatusKeepingPlace(of: query.id)
        let initialState = status.state
        _ = try poll(for: TimeInterval(query.waitSeconds), every: Self.sessionPollSeconds) {
            status = try readStatusKeepingPlace(of: query.id)
            return status.state != initialState || status.state == .ended
        }
        return try makeSessionOutput(query.id, status)
    }

    /// A session in the line keeps its place while someone asks about it; an active one is not kept alive by `session`.
    private func readStatusKeepingPlace(of id: SessionID) throws -> SessionStatus {
        let status = try sessionStore.readStatus(id, now: clock())
        if status.state == .waiting { try sessionStore.touchActivity(id, now: clock()) }
        return status
    }

    private func makeSessionOutput(_ id: SessionID, _ status: SessionStatus) throws -> SessionOutput {
        SessionOutput(
            id: id, status: status, driver: try sessionStore.readRequest(id).driver,
            lastActivityAt: sessionStore.readLastActivity(of: id))
    }

    // MARK: session-end

    func endSession(_ id: SessionID) throws -> SessionOutput {
        let sweeper = try makeDeadSessionSweeper()
        var status = try sessionStore.readStatus(id, now: clock())
        if status.state == .ended {
            try sweeper.sweep(id)  // A keeper that died leaves its app and its state to be cleaned up.
            return try makeSessionOutput(id, status)
        }

        try sessionStore.requestEnd(id)
        try sessionLaunching.stop(id, SIGTERM)
        _ = try poll(for: Self.sessionEndWaitSeconds, every: Self.sessionPollSeconds) {
            try sweeper.sweep(id)  // Records keeper_died when the keeper is gone and never wrote the end.
            status = try sessionStore.readStatus(id, now: clock())
            return status.state == .ended
        }
        return try makeSessionOutput(id, status)
    }

    // MARK: run-session

    /// The keeper process. Ignores SIGHUP and SIGPIPE and treats SIGTERM as a request to end the session.
    func runSessionKeeper(_ id: SessionID) throws -> Int32 {
        let termination = TerminationSignal()
        termination.startListening()
        defer { termination.stopListening() }
        let keeper = SessionKeeper(
            paths: paths, now: clock, sleep: { Thread.sleep(forTimeInterval: $0) },
            isTerminationRequested: { termination.wasRequested }, appControl: try makeAppControl(),
            simulatorPool: simulatorPool,
            liveCopies: LiveCopyHost(
                tools: tools, executableDirectory: try executableDirectory(),
                provenDirectory: paths.root.appending(path: "live", directoryHint: .isDirectory)))
        return keeper.run(id)
    }

    // MARK: status and `ui` support

    func listActiveSessions() throws -> [SessionSummary] {
        var summaries: [SessionSummary] = []
        for id in try sessionStore.listSessionIDs() {
            do {
                let status = try sessionStore.readStatus(id, now: clock())
                if status.state == .ended { continue }
                summaries.append(
                    SessionSummary(
                        id: id, status: status, request: try sessionStore.readRequest(id),
                        lastActivityAt: sessionStore.readLastActivity(of: id)))
            } catch SessionStoreError.notFound {
                continue  // A session being created has its directory before its files.
            }
        }
        return summaries
    }

    func makeAppControl() throws -> AppControl {
        AppControl(tools: tools, executableDirectory: try executableDirectory(), simulatorPool: simulatorPool,
            desktop: desktop)
    }

    /// For a `ui` action: waits for a starting session, refuses an ended one, takes the session's
    /// `action.lock` and counts the call as activity. The caller releases the returned value.
    func resolveActiveSession(_ id: SessionID) throws -> ActiveSession {
        try ActiveSessionResolver(store: sessionStore, clock: clock).resolve(id)
    }
}

// MARK: output shapes (the JSON contract documented in docs/mac-run.md)

struct SessionStartOutput: Encodable {
    let sessionID: String
    let state: SessionState
    let target: SessionTarget

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case state, target
    }
}

/// `state.json` plus the session's id and the time of its last activity.
struct SessionOutput: Encodable {
    let id: SessionID
    let status: SessionStatus
    /// Present for macOS sessions.
    let driver: SessionDriver?
    let lastActivityAt: Date

    init(id: SessionID, status: SessionStatus, driver: SessionDriver?, lastActivityAt: Date?) {
        self.id = id
        self.status = status
        self.driver = driver
        self.lastActivityAt = lastActivityAt ?? status.startedAt
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case driver
        case lastActivityAt = "last_activity_at"
    }

    func encode(to encoder: Encoder) throws {
        try status.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .sessionID)
        try container.encodeIfPresent(driver, forKey: .driver)
        try container.encode(lastActivityAt, forKey: .lastActivityAt)
    }
}

struct SessionSummary: Encodable {
    let sessionID: String
    let target: SessionTarget
    let state: SessionState
    let message: String
    let appBundleID: String
    let resource: String?
    let device: String?
    let startedAt: Date
    let lastActivityAt: Date
    let endsAt: Date?

    init(id: SessionID, status: SessionStatus, request: SessionRequest, lastActivityAt: Date?) {
        sessionID = id.rawValue
        target = status.target
        state = status.state
        message = status.message
        appBundleID = status.app.bundleID
        resource = status.resource
        device = request.device
        startedAt = status.startedAt
        self.lastActivityAt = lastActivityAt ?? status.startedAt
        endsAt = status.endsAt
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case target, state, message
        case appBundleID = "app_bundle_id"
        case resource, device
        case startedAt = "started_at"
        case lastActivityAt = "last_activity_at"
        case endsAt = "ends_at"
    }
}
