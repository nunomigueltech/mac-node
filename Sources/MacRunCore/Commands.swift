import Foundation
import LiveCopyCore

/// How the subcommands start and signal a job's runner process. Tests replace it so no process is spawned.
struct JobLaunching: Sendable {
    var launch: @Sendable (JobID) throws -> Void
    var stop: @Sendable (JobID, Int32) throws -> Void

    static func detachedProcess(paths: MacTestPaths) -> JobLaunching {
        let launcher = JobLauncher(store: JobStore(paths: paths))
        return JobLaunching(
            launch: { id in
                let executableDirectory = try ExecutableLocation.currentExecutableDirectory()
                try launcher.launch(id, executablePath: executableDirectory.appending(path: "mac-run").path)
            },
            stop: { id, signal in try launcher.stop(id, signal: signal) }
        )
    }
}

/// How the subcommands start and signal a session's keeper process. Tests replace it so no process is spawned.
struct SessionLaunching: Sendable {
    var launch: @Sendable (SessionID) throws -> Void
    var stop: @Sendable (SessionID, Int32) throws -> Void

    static func detachedProcess(paths: MacTestPaths) -> SessionLaunching {
        let launcher = SessionLauncher(store: SessionStore(paths: paths))
        return SessionLaunching(
            launch: { id in
                let executableDirectory = try ExecutableLocation.currentExecutableDirectory()
                try launcher.launch(id, executablePath: executableDirectory.appending(path: "mac-run").path)
            },
            stop: { id, signal in try launcher.stop(id, signal: signal) }
        )
    }
}

enum CommandResult: Equatable {
    /// Printed to stdout followed by a newline.
    case output(String)
    /// The command already wrote its output; the process exits with this code.
    case exitCode(Int32)
}

struct MacRun {
    static let followPollSeconds: TimeInterval = 1
    static let jobPollSeconds: TimeInterval = 0.5
    static let cancelWaitSeconds: TimeInterval = 25
    static let cancelKillAfterSeconds: TimeInterval = 20

    let paths: MacTestPaths
    let clock: @Sendable () -> Date
    let jobLaunching: JobLaunching
    let sessionLaunching: SessionLaunching
    /// Where `macui` and `AXe/` are found. Resolved when needed.
    let executableDirectory: @Sendable () throws -> URL
    let readWifiStatus: @Sendable () -> WifiStatus?
    let readMemoryPressure: @Sendable () -> MemoryPressure?
    let simulatorPoolConfiguration: SimulatorPoolConfiguration
    let tools: any ToolRunning
    let desktop: DesktopPreparation

    var jobStore: JobStore { JobStore(paths: paths) }
    var sessionStore: SessionStore { SessionStore(paths: paths) }
    var workspaceStore: WorkspaceStore { WorkspaceStore(paths: paths) }

    var simulatorPool: SimulatorPool {
        SimulatorPool(
            configuration: simulatorPoolConfiguration,
            tools: tools,
            log: { reportOnStandardError("mac-run: \($0)") },
            isOwnerAlive: { [paths] in $0.isAlive(in: paths) }
        )
    }

    func run(arguments: [String]) throws(CommandLineError) -> CommandResult {
        do {
            return try execute(CommandParser.parse(arguments, now: clock()))
        } catch let error as CommandLineError {
            throw error
        } catch let error as JobStoreError {
            throw CommandLineError.invalidInput(error.description)
        } catch let error as WorkspaceError {
            throw CommandLineError.invalidInput(error.description)
        } catch let error as SourcePathError {
            throw CommandLineError.invalidInput(error.description)
        } catch let error as SessionStoreError {
            throw CommandLineError.invalidInput(error.description)
        } catch let error as BuiltAppError {
            throw CommandLineError.invalidInput(error.description)
        } catch let error as GarbageCollectionError {
            throw CommandLineError.busy(error.description)
        } catch {
            throw CommandLineError.internalFailure(describeForUser(error))
        }
    }

    /// A development root has its own jobs, sessions and locks, but production's simulators and caches: what would
    /// run tests or delete there is refused.
    private func refuseOnDevelopmentRoot(_ command: Command) throws {
        guard paths.isDevelopmentRoot else { return }
        // A hidden-ui job uses no simulator and no desktop, and keeps what it builds and stages in the root.
        let isRefused =
            switch command {
            case .submit(_, let request): request.kind != .hiddenUI
            case .runJob(let id): try jobStore.readRequest(id).kind != .hiddenUI
            case .reap, .simsSetup, .gc: true
            case .sessionStart(let request): request.target != .live
            default: false
            }
        guard isRefused else { return }
        throw CommandLineError.refused(
            "A development root allows only live apps and hidden-ui jobs; unset \(MacTestPaths.developmentRootVariable)")
    }

    private func execute(_ command: Command) throws -> CommandResult {
        try refuseOnDevelopmentRoot(command)
        switch command {
        case .help(let usage): return .output(usage)
        case .workspaceInit(let sourcePath, let branch, let client):
            return try encode(initializeWorkspace(sourcePath, branch, client))
        case .workspaces: return try encode(listWorkspaces())
        case .submit(let workspace, let request): return try encode(submit(request, in: workspace))
        case .job(let query): return try encode(showJob(query))
        case .followJob(let id, let logOffset): return .exitCode(try followJob(id, fromOffset: logOffset))
        case .results(let id): return try encode(showResults(id))
        case .cancel(let id): return try encode(cancelJob(id))
        case .status: return try encode(showStatus())
        case .simsSetup: return try encode(setUpSimulators())
        case .runJob(let id): return .exitCode(JobRunner(paths: paths).run(id))
        case .sessionStart(let request): return try encode(startSession(request))
        case .session(let query): return try encode(showSession(query))
        case .sessionEnd(let id): return try encode(endSession(id))
        case .runSession(let id): return .exitCode(try runSessionKeeper(id))
        case .ui(let request): return try encode(performUI(request))
        case .gc(let request): return try encode(collectGarbage(request))
        case .drain(let isResume): return try encode(drain(isResume: isResume))
        case .reap: return try encode(reap())
        case .doctor(let isInteractive): return try encode(Doctor(paths: paths, isInteractive: isInteractive).run())
        }
    }

    // MARK: workspace-init

    private func initializeWorkspace(
        _ sourcePath: String, _ branch: String?, _ client: ClientKind?
    ) throws -> WorkspaceInitOutput {
        let id = try workspaceStore.initialize(sourcePath: sourcePath, branch: branch, client: client, now: clock())
        return WorkspaceInitOutput(
            workspaceID: id.rawValue,
            srcPath: "\(id.rawValue)/src/",
            meta: try workspaceStore.readMeta(id)
        )
    }

    // MARK: workspaces

    private func listWorkspaces() throws -> WorkspacesOutput {
        var entries: [WorkspacesOutput.Entry] = []
        for id in try workspaceStore.listWorkspaceIDs() {
            do {
                entries.append(WorkspacesOutput.Entry(id: id, meta: try workspaceStore.readMeta(id)))
            } catch {
                reportOnStandardError("mac-run: Skipping workspace \(id): \(describeForUser(error))")
            }
        }
        return WorkspacesOutput(workspaces: entries)
    }

    // MARK: submit

    /// Checked before a job or session is created, so a draining Mac leaves nothing behind.
    func refuseWhileDraining() throws {
        guard FileManager.default.fileExists(atPath: paths.drainFile.path) else { return }
        throw CommandLineError.busy("The Mac is draining for maintenance; run 'mac-test drain --resume' when done")
    }

    private func submit(_ request: JobRequest, in workspace: WorkspaceID) throws -> SubmitOutput {
        try refuseWhileDraining()
        _ = try workspaceStore.readMeta(workspace)
        try rejectPathsEscapingSource(of: request, in: workspaceStore.layout(for: workspace).sourceDirectory)

        let id = try jobStore.create(request, now: clock())
        do {
            try jobLaunching.launch(id)
        } catch {
            let outcome = JobOutcome.error
            try jobStore.writeStatus(
                JobStatus(
                    state: .failed,
                    message: "Could not start the job runner: \(describeForUser(error))",
                    updatedAt: clock(),
                    outcome: outcome,
                    exitCode: outcome.exitCode
                ),
                for: id
            )
            throw CommandLineError.internalFailure("Could not start job \(id): \(describeForUser(error))")
        }
        return SubmitOutput(jobID: id.rawValue, workspaceID: workspace.rawValue, state: .queued)
    }

    /// The source tree may not be synced yet, so only paths that already exist can be checked.
    /// `--workspace-file` and `--project` are relative to `src/`, like `--subdir`.
    private func rejectPathsEscapingSource(of request: JobRequest, in sourceDirectory: URL) throws {
        let relativePaths = [
            ("--subdir", request.subdir), ("--workspace-file", request.workspaceFile), ("--project", request.project),
        ]
        for case (let option, let path?) in relativePaths {
            _ = try resolveIfPresent(path, within: sourceDirectory, option: option)
        }
    }

    private func resolveIfPresent(_ relativePath: String, within root: URL, option: String) throws -> URL? {
        let candidate = root.appending(path: relativePath)
        guard FileManager.default.fileExists(atPath: candidate.path(percentEncoded: false)) else { return nil }
        return try SourcePathResolution.resolve(relativePath, within: root, option: option)
    }

    // MARK: job

    private func showJob(_ query: JobQuery) throws -> JobOutput {
        var status = try jobStore.readStatus(query.id, now: clock())
        let initialState = status.state
        _ = try poll(for: TimeInterval(query.waitSeconds), every: Self.jobPollSeconds) {
            status = try jobStore.readStatus(query.id, now: clock())
            return status.state != initialState || status.state.isTerminal
        }
        let log = try jobStore.readLog(query.id, fromOffset: query.logOffset, maxBytes: query.maxLogBytes)
        return JobOutput(status: status, id: query.id, log: log)
    }

    /// Only reads, so a follower that is killed (SSH drop) leaves the job untouched.
    private func followJob(_ id: JobID, fromOffset: UInt64) throws -> Int32 {
        var offset = fromOffset
        while true {
            let status = try jobStore.readStatus(id, now: clock())
            let log = try jobStore.readLog(id, fromOffset: offset, maxBytes: Int.max)
            FileHandle.standardOutput.write(Data(log.text.utf8))
            offset = log.nextOffset
            if status.state.isTerminal {
                return reportFollowedJobEnd(id, status)
            }
            Thread.sleep(forTimeInterval: Self.followPollSeconds)
        }
    }

    private func reportFollowedJobEnd(_ id: JobID, _ status: JobStatus) -> Int32 {
        let exitCode = status.exitCode ?? status.outcome?.exitCode ?? JobOutcome.error.exitCode
        let outcomeName = status.outcome?.rawValue ?? "unknown"
        let line = Self.followedJobEndLine(id, status, outcomeName: outcomeName, exitCode: exitCode)
        FileHandle.standardError.write(Data(line.utf8))
        return exitCode
    }

    /// The message is the job's final one, which says why a job ended with `error` (for example a system dialog).
    static func followedJobEndLine(_ id: JobID, _ status: JobStatus, outcomeName: String, exitCode: Int32) -> String {
        let message = status.message.isEmpty ? "" : ": \(status.message)"
        return "mac-run: job \(id) \(status.state.rawValue): \(outcomeName) (exit \(exitCode))\(message)\n"
    }

    // MARK: results

    private func showResults(_ id: JobID) throws -> ResultsOutput {
        let status = try jobStore.readStatus(id, now: clock())
        var output = ResultsOutput(
            jobID: id.rawValue, workspaceID: try jobStore.readRequest(id).workspaceID, state: status.state, outcome: status.outcome, exitCode: status.exitCode,
            message: status.message, resultsDirectory: nil, summary: nil
        )
        guard status.state.isTerminal, let result = try jobStore.readResult(id) else { return output }

        output.resultsDirectory = result.resultsDirectory
        let summaryFile = URL(filePath: result.resultsDirectory).appending(path: "summary.json")
        output.summary = try ContractJSON.readIfPresent(ResultSummary.self, from: summaryFile)
        return output
    }

    // MARK: cancel

    private func cancelJob(_ id: JobID) throws -> CancelOutput {
        let initialStatus = try jobStore.readStoredStatus(id)
        if initialStatus.state.isTerminal {
            return CancelOutput(jobID: id.rawValue, status: initialStatus)
        }

        try jobStore.requestCancel(id)
        try jobLaunching.stop(id, SIGTERM)
        let termSentAt = Date()
        var isKillSent = false
        var status = initialStatus
        _ = try poll(for: Self.cancelWaitSeconds, every: Self.jobPollSeconds) {
            let isRunnerAlive = jobStore.isRunnerAlive(id)
            status = try jobStore.readStoredStatus(id)
            if !isRunnerAlive {
                if !status.state.isTerminal { status = try markCancelledWithoutRunner(id) }
                return true
            }
            if status.state.isTerminal { return true }
            if !isKillSent, Date().timeIntervalSince(termSentAt) >= Self.cancelKillAfterSeconds {
                try jobLaunching.stop(id, SIGKILL)
                isKillSent = true
            }
            return false
        }
        // A runner that was killed, now or before, stopped none of its processes.
        if !jobStore.isRunnerAlive(id) {
            try stopProcessesOfDeadRunner(id)
            let request = try jobStore.readRequest(id)
            if request.kind == .package || request.kind == .hiddenUI,
                let workspaceID = WorkspaceID(validating: request.workspaceID)
            {
                stopOrphanedScratchTests(inWorkspace: workspaceID)
            }
        }
        return CancelOutput(jobID: id.rawValue, status: status)
    }

    /// Nothing else will ever write a terminal state for a job whose runner is gone.
    private func markCancelledWithoutRunner(_ id: JobID) throws -> JobStatus {
        let outcome = JobOutcome.cancelled
        let now = clock()
        let status = JobStatus(
            state: .cancelled,
            message: "Cancelled before the runner finished",
            updatedAt: now,
            outcome: outcome,
            exitCode: outcome.exitCode
        )
        try jobStore.writeStatus(status, for: id)

        let request = try jobStore.readRequest(id)
        let resultsDirectory = WorkspaceID(validating: request.workspaceID)
            .map { workspaceStore.layout(for: $0).resultsDirectory(for: id).path } ?? ""
        try jobStore.writeResult(
            JobResult(outcome: outcome, exitCode: outcome.exitCode, resultsDirectory: resultsDirectory, finishedAt: now),
            for: id
        )
        return status
    }

    // MARK: status

    private func showStatus() throws -> StatusOutput {
        let lockTable = LockTable(paths: paths)
        let lockLine = LockLine(paths: paths, now: clock)
        let waiters = try lockLine.readWaiters(for: Resource.allCases.map(\.rawValue))
        let resources = Resource.allCases.map { resource in
            ResourceStatus(
                name: resource.rawValue,
                holder: LockAcquisition.currentHolder(of: lockTable.lock(for: resource)),
                waiting: waiters.filter { $0.lockNames.contains(resource.rawValue) })
        }
        return StatusOutput(
            resources: resources,
            jobs: try listQueuedJobs(),
            sessions: try listActiveSessions(),
            diskFreeBytes: try GarbageCollector.readFreeDiskBytes(of: paths.root),
            xcodeVersion: readXcodeVersion(),
            wifi: readWifiStatus(),
            memoryPressure: readMemoryPressure(),
            internalDiskFreeBytes: try InternalDisk.readFreeBytes(stageRoot: paths.stageRoot),
            stageBytes: try InternalDisk.readStageBytes(paths: paths)
        )
    }

    private func listQueuedJobs() throws -> [QueuedJob] {
        var queuedJobs: [QueuedJob] = []
        for id in try jobStore.listJobIDs() {
            do {
                let status = try jobStore.readStatus(id, now: clock())
                if status.state.isTerminal { continue }
                queuedJobs.append(QueuedJob(id: id, status: status, request: try jobStore.readRequest(id)))
            } catch JobStoreError.notFound {
                continue  // A job being created has its directory before its files.
            }
        }
        return queuedJobs
    }

    private func readXcodeVersion() -> String? {
        guard let output = try? ProcessRunner.run(XcodebuildInvocation.xcodebuildPath, ["-version"]),
            output.exitStatus == 0
        else { return nil }
        return String(decoding: output.standardOutput, as: UTF8.self)
            .split(whereSeparator: \.isNewline).first.map(String.init)
    }

    // MARK: sims-setup

    /// Holds both simulator slots, so no iOS test job uses the device set while the goldens change.
    private func setUpSimulators() throws -> SimsSetupOutput {
        let lockTable = LockTable(paths: paths)
        var heldSlots: [HeldLock] = []
        defer { heldSlots.forEach { $0.release() } }
        for slot in Resource.simSlots {
            guard let heldSlot = try LockAcquisition.tryAcquire(lockTable.lock(for: slot), holder: nil) else {
                throw CommandLineError.internalFailure(
                    "\(slot.rawValue) is in use; run sims-setup when no iOS test is running")
            }
            heldSlots.append(heldSlot)
        }

        return SimsSetupOutput(
            deviceSet: simulatorPoolConfiguration.deviceSetDirectory.path,
            goldens: try simulatorPool.ensureGoldens().map(SimsSetupOutput.Golden.init)
        )
    }

    // MARK: gc

    private func collectGarbage(_ request: GarbageCollectionRequest) throws -> GarbageCollectionReport {
        try GarbageCollector(paths: paths, now: clock).run(
            schedule: request.schedule, isDryRun: request.isDryRun, goneWorkspaces: request.goneWorkspaces)
    }

    // MARK: drain

    private func drain(isResume: Bool) throws -> DrainOutput {
        if isResume {
            try removeDrainFile()
        } else {
            try Data().write(to: paths.drainFile, options: .atomic)
        }
        let runningJobs = try listQueuedJobs().map(\.jobID)
        let activeSessions = try listActiveSessions().map(\.sessionID)
        return DrainOutput(
            isDraining: !isResume, runningJobs: runningJobs, activeSessions: activeSessions,
            isSafeToRestart: runningJobs.isEmpty && activeSessions.isEmpty)
    }

    /// Unlinks exactly the one fixed file, so a directory or link put there is never followed or emptied.
    private func removeDrainFile() throws {
        let path = paths.drainFile.path
        guard unlink(path) == 0 || errno == ENOENT else {
            throw CommandLineError.internalFailure("Cannot remove \(path): \(String(cString: strerror(errno)))")
        }
    }

    // MARK: reap

    private func reap() throws -> ReapOutput {
        let endedSessions = try makeDeadSessionSweeper().sweepAll()
        for jobID in try jobStore.listJobIDs() where isUnfinished(jobID) && !jobStore.isRunnerAlive(jobID) {
            try stopProcessesOfDeadRunner(jobID)
        }
        // Before `simctl`, which can hang while an orphan fills the memory.
        stopOrphanedScratchTests()
        let removedSimulatorCopies = try simulatorPool.removeStaleCopies()
        return ReapOutput(
            endedSessions: endedSessions.map(\.rawValue), removedSimulatorCopies: removedSimulatorCopies)
    }

    private func isUnfinished(_ id: JobID) -> Bool {
        // A job being created has its directory before its files.
        (try? jobStore.readStoredStatus(id))?.state.isTerminal == false
    }

    /// Stops what is left in the session that a runner led, such as a build. While one of those processes lives, no
    /// other process gets the runner's id, so a live process with that id means the id is no longer the runner's.
    private func stopProcessesOfDeadRunner(_ id: JobID) throws {
        guard let runnerPID = try DetachedProcess.readProcessID(from: jobStore.files(for: id).runnerPID),
            !desktop.readProcesses().contains(where: { $0.pid == runnerPID })
        else { return }
        var processes = JobProcesses(desktop: desktop, sessionID: runnerPID, directories: [])
        processes.stop(origin: "left by job \(id)") { reportOnStandardError("mac-run: \($0)") }
    }

    // MARK: helpers

    /// Returns whether `isDone` became true before `timeoutSeconds` passed. Always checks once.
    func poll(for timeoutSeconds: TimeInterval, every intervalSeconds: TimeInterval, _ isDone: () throws -> Bool)
        rethrows -> Bool
    {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while true {
            if try isDone() { return true }
            let secondsLeft = deadline.timeIntervalSinceNow
            guard secondsLeft > 0 else { return false }
            Thread.sleep(forTimeInterval: min(intervalSeconds, secondsLeft))
        }
    }

    func encode<Output: Encodable>(_ output: Output) throws -> CommandResult {
        return .output(String(decoding: try ContractJSON.makeEncoder().encode(output), as: UTF8.self))
    }
}

/// Entry point used by `main.swift`.
public enum MacRunMain {
    public static func run(arguments: [String]) -> Int32 {
        run(arguments: arguments, paths: MacTestPaths.current)
    }

    static func run(arguments: [String], paths: MacTestPaths) -> Int32 {
        let macRun = MacRun(paths: paths, clock: { Date() }, jobLaunching: .detachedProcess(paths: paths),
            sessionLaunching: .detachedProcess(paths: paths),
            executableDirectory: ExecutableLocation.currentExecutableDirectory,
            readWifiStatus: WifiStatus.readFromCoreWLAN, readMemoryPressure: MemoryPressure.readFromKernel,
            simulatorPoolConfiguration: .production, tools: SystemTools(), desktop: .live
        )
        do {
            switch try macRun.run(arguments: arguments) {
            case .output(let text):
                print(text)
                return 0
            case .exitCode(let code):
                return code
            }
        } catch {
            FileHandle.standardError.write(Data("mac-run: \(error)\n".utf8))
            return error.exitCode
        }
    }
}

// MARK: output shapes (the JSON contract documented in docs/mac-run.md)

struct WorkspaceInitOutput: Encodable {
    let workspaceID: String
    let srcPath: String
    let meta: WorkspaceMeta

    private enum CodingKeys: String, CodingKey {
        case workspaceID = "workspace_id"
        case srcPath = "src_path"
        case meta
    }
}

struct WorkspacesOutput: Encodable {
    struct Entry: Encodable {
        let workspaceID: String
        let sourcePath: String
        let client: ClientKind
        let branch: String?
        let lastUsedAt: Date

        init(id: WorkspaceID, meta: WorkspaceMeta) {
            workspaceID = id.rawValue
            sourcePath = meta.sourcePath
            client = meta.recordedClient
            branch = meta.branch
            lastUsedAt = meta.lastUsedAt
        }

        private enum CodingKeys: String, CodingKey {
            case workspaceID = "workspace_id"
            case sourcePath = "source_path"
            case client, branch
            case lastUsedAt = "last_used_at"
        }
    }

    let workspaces: [Entry]
}

struct DrainOutput: Encodable {
    let isDraining: Bool
    let runningJobs: [String]
    let activeSessions: [String]
    let isSafeToRestart: Bool

    private enum CodingKeys: String, CodingKey {
        case isDraining = "draining"
        case runningJobs = "running_jobs"
        case activeSessions = "active_sessions"
        case isSafeToRestart = "safe_to_restart"
    }
}

struct ReapOutput: Encodable {
    let endedSessions: [String]
    let removedSimulatorCopies: [String]

    private enum CodingKeys: String, CodingKey {
        case endedSessions = "sessions_ended"
        case removedSimulatorCopies = "simulator_copies_removed"
    }
}

struct SubmitOutput: Encodable {
    let jobID: String
    let workspaceID: String
    let state: JobState

    private enum CodingKeys: String, CodingKey {
        case jobID = "job_id"
        case workspaceID = "workspace_id"
        case state
    }
}

struct JobOutput: Encodable {
    let jobID: String
    let state: JobState
    let message: String
    let updatedAt: Date
    let outcome: JobOutcome?
    let exitCode: Int32?
    let log: String
    let logOffset: UInt64
    let logTruncated: Bool

    init(status: JobStatus, id: JobID, log: LogChunk) {
        jobID = id.rawValue
        state = status.state
        message = status.message
        updatedAt = status.updatedAt
        outcome = status.outcome
        exitCode = status.exitCode
        self.log = log.text
        logOffset = log.nextOffset
        logTruncated = log.isTruncated
    }

    private enum CodingKeys: String, CodingKey {
        case jobID = "job_id"
        case state, message
        case updatedAt = "updated_at"
        case outcome
        case exitCode = "exit_code"
        case log
        case logOffset = "log_offset"
        case logTruncated = "log_truncated"
    }
}

struct ResultsOutput: Encodable {
    let jobID: String
    let workspaceID: String
    let state: JobState
    let outcome: JobOutcome?
    let exitCode: Int32?
    let message: String
    var resultsDirectory: String?
    var summary: ResultSummary?

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jobID, forKey: .jobID)
        try container.encode(workspaceID, forKey: .workspaceID)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(outcome, forKey: .outcome)
        try container.encodeIfPresent(exitCode, forKey: .exitCode)
        try container.encode(message, forKey: .message)
        try container.encodeIfPresent(resultsDirectory, forKey: .resultsDirectory)
        try container.encode(summary, forKey: .summary)  // null when absent, never omitted
    }

    private enum CodingKeys: String, CodingKey {
        case jobID = "job_id"
        case workspaceID = "workspace_id"
        case state, outcome, message
        case exitCode = "exit_code"
        case resultsDirectory = "results_directory"
        case summary
    }
}

struct CancelOutput: Encodable {
    let jobID: String
    let state: JobState
    let outcome: JobOutcome?

    init(jobID: String, status: JobStatus) {
        self.jobID = jobID
        state = status.state
        outcome = status.outcome
    }

    private enum CodingKeys: String, CodingKey {
        case jobID = "job_id"
        case state, outcome
    }
}

struct ResourceStatus: Encodable {
    let name: String
    let holder: LockHolder?
    let waiting: [LockWaiter]

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(holder, forKey: .holder)  // null when free, never omitted
        try container.encode(waiting, forKey: .waiting)  // empty when nobody waits, never omitted
    }

    private enum CodingKeys: String, CodingKey {
        case name, holder, waiting
    }
}

struct QueuedJob: Encodable {
    let jobID: String
    let state: JobState
    let message: String
    let workspaceID: String
    let action: JobAction
    let platform: Platform
    let kind: TestKind?
    let client: ClientKind
    let submittedAt: Date

    init(id: JobID, status: JobStatus, request: JobRequest) {
        jobID = id.rawValue
        state = status.state
        message = status.message
        workspaceID = request.workspaceID
        action = request.action
        platform = request.platform
        kind = request.kind
        client = request.client
        submittedAt = request.submittedAt
    }

    private enum CodingKeys: String, CodingKey {
        case jobID = "job_id"
        case state, message
        case workspaceID = "workspace_id"
        case action, platform, kind, client
        case submittedAt = "submitted_at"
    }
}

struct StatusOutput: Encodable {
    let resources: [ResourceStatus]
    let jobs: [QueuedJob]
    let sessions: [SessionSummary]
    let diskFreeBytes: Int
    let xcodeVersion: String?
    let wifi: WifiStatus?
    let memoryPressure: MemoryPressure?
    let internalDiskFreeBytes: Int
    let stageBytes: Int

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(resources, forKey: .resources)
        try container.encode(jobs, forKey: .jobs)
        try container.encode(sessions, forKey: .sessions)
        try container.encode(diskFreeBytes, forKey: .diskFreeBytes)
        try container.encode(xcodeVersion, forKey: .xcodeVersion)  // null when xcodebuild fails, never omitted
        try container.encode(wifi, forKey: .wifi)  // null without an associated Wi-Fi interface, never omitted
        try container.encode(memoryPressure, forKey: .memoryPressure)  // null when the sysctl is unreadable, never omitted
        try container.encode(internalDiskFreeBytes, forKey: .internalDiskFreeBytes)
        try container.encode(stageBytes, forKey: .stageBytes)
    }

    private enum CodingKeys: String, CodingKey {
        case resources, jobs, sessions, wifi
        case diskFreeBytes = "disk_free_bytes"
        case xcodeVersion = "xcode_version"
        case memoryPressure = "memory_pressure"
        case internalDiskFreeBytes = "internal_disk_free_bytes"
        case stageBytes = "stage_bytes"
    }
}

struct SimsSetupOutput: Encodable {
    struct Golden: Encodable {
        let model: String
        let name: String
        let udid: String
        let runtime: String
        let change: String

        init(_ result: GoldenSetupResult) {
            model = result.modelName
            name = result.deviceName
            udid = result.udid
            runtime = result.runtimeIdentifier
            change = result.change.rawValue
        }
    }

    let deviceSet: String
    let goldens: [Golden]

    private enum CodingKeys: String, CodingKey {
        case deviceSet = "device_set"
        case goldens
    }
}
