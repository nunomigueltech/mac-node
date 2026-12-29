import Foundation

/// The seam between the runner and the Xcode tools, so tests can fake `xcodebuild` and `xcrun`.
protocol ToolRunning: Sendable {
    func run(
        _ executablePath: String,
        _ arguments: [String],
        currentDirectory: URL?,
        timeoutSeconds: TimeInterval?,
        additionalEnvironment: [String: String]
    ) throws -> ProcessOutput

    func runAppendingOutput(
        _ executablePath: String,
        _ arguments: [String],
        currentDirectory: URL?,
        logFile: URL,
        timeoutSeconds: TimeInterval?,
        additionalEnvironment: [String: String],
        onLaunch: (@Sendable (Int32) -> Void)?
    ) throws -> Int32
}

extension ToolRunning {
    func run(_ executablePath: String, _ arguments: [String], currentDirectory: URL?) throws -> ProcessOutput {
        try run(executablePath, arguments, currentDirectory: currentDirectory, timeoutSeconds: nil)
    }

    func run(
        _ executablePath: String,
        _ arguments: [String],
        currentDirectory: URL?,
        timeoutSeconds: TimeInterval?
    ) throws -> ProcessOutput {
        try run(
            executablePath, arguments, currentDirectory: currentDirectory, timeoutSeconds: timeoutSeconds,
            additionalEnvironment: [:])
    }
}

struct SystemTools: ToolRunning {
    func run(
        _ executablePath: String,
        _ arguments: [String],
        currentDirectory: URL?,
        timeoutSeconds: TimeInterval?,
        additionalEnvironment: [String: String]
    ) throws -> ProcessOutput {
        try ProcessRunner.run(
            executablePath, arguments, currentDirectory: currentDirectory, timeoutSeconds: timeoutSeconds,
            additionalEnvironment: additionalEnvironment)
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
        try ProcessRunner.runAppendingOutput(
            executablePath, arguments, currentDirectory: currentDirectory, logFile: logFile,
            timeoutSeconds: timeoutSeconds,
            additionalEnvironment: additionalEnvironment, onLaunch: onLaunch)
    }
}

/// The most one compile under the build lock may take. The slowest good build measured took 100 s.
let compileTimeLimitSeconds: TimeInterval = 300

/// Runs one queued job: takes its locks in a fixed order, runs the Xcode tools and records the outcome
/// in the job's files, which are all that clients read.
public struct JobRunner: Sendable {
    private static let runnerLockWaitSeconds: TimeInterval = 5

    let paths: MacTestPaths
    let tools: any ToolRunning
    let now: @Sendable () -> Date
    let lockPollInterval: TimeInterval
    let simulatorPoolConfiguration: SimulatorPoolConfiguration
    let readFreeBytes: @Sendable (URL) throws -> Int
    let desktop: DesktopPreparation
    let processCheckInterval: TimeInterval
    let compileTimeLimit: TimeInterval
    /// The session this runner leads, which every process of its job is in; nil when it leads none.
    let sessionID: Int32?

    public init(paths: MacTestPaths) {
        self.init(
            paths: paths, tools: SystemTools(), now: { Date() }, lockPollInterval: 1,
            simulatorPoolConfiguration: .production, desktop: .live,
            sessionID: getsid(0) == getpid() ? getpid() : nil)
    }

    init(
        paths: MacTestPaths,
        tools: any ToolRunning,
        now: @escaping @Sendable () -> Date,
        lockPollInterval: TimeInterval,
        simulatorPoolConfiguration: SimulatorPoolConfiguration,
        desktop: DesktopPreparation,
        readFreeBytes: @escaping @Sendable (URL) throws -> Int = GarbageCollector.readFreeDiskBytes(of:),
        processCheckInterval: TimeInterval = 1,
        compileTimeLimit: TimeInterval = compileTimeLimitSeconds,
        sessionID: Int32? = nil
    ) {
        self.paths = paths
        self.tools = tools
        self.now = now
        self.lockPollInterval = lockPollInterval
        self.simulatorPoolConfiguration = simulatorPoolConfiguration
        self.readFreeBytes = readFreeBytes
        self.desktop = desktop
        self.processCheckInterval = processCheckInterval
        self.compileTimeLimit = compileTimeLimit
        self.sessionID = sessionID
    }

    /// Never throws. Returns the job's exit code, or 70 without touching the job's status
    /// when another runner owns the job.
    public func run(_ id: JobID) -> Int32 {
        let store = JobStore(paths: paths)
        guard store.exists(id) else {
            reportOnStandardError("Job \(id) does not exist")
            return JobOutcome.error.exitCode
        }
        guard let runnerLock = acquireRunnerLock(for: id, store: store) else {
            reportOnStandardError("Job \(id) is already owned by another runner")
            return JobOutcome.error.exitCode
        }
        defer { runnerLock.release() }

        do {
            let request = try store.readRequest(id)
            guard let workspaceID = WorkspaceID(validating: request.workspaceID) else {
                throw JobRunnerError.invalidWorkspaceID(request.workspaceID)
            }
            return JobExecution(id: id, request: request, workspaceID: workspaceID, runner: self).run()
        } catch {
            return failWithoutRequest(id, error: error, store: store)
        }
    }

    private func acquireRunnerLock(for id: JobID, store: JobStore) -> HeldLock? {
        let client = (try? store.readRequest(id))?.client ?? .agent
        let holder = LockHolder(jobID: id.rawValue, client: client, since: now())
        // A status reader may probe the lock for a moment, so a short wait is not a sign of another runner.
        let deadline = Date().addingTimeInterval(Self.runnerLockWaitSeconds)
        return try? LockAcquisition.acquireFirst(
            of: [store.runnerLock(for: id)],
            holder: holder,
            deadline: deadline,
            pollInterval: lockPollInterval,
            onWaiting: { _, _ in }
        )
    }

    /// A job whose request cannot be read has no workspace to put results in.
    private func failWithoutRequest(_ id: JobID, error: Error, store: JobStore) -> Int32 {
        let outcome = JobOutcome.error
        let status = JobStatus(
            state: .failed,
            message: describeForUser(error),
            updatedAt: now(),
            outcome: outcome,
            exitCode: outcome.exitCode
        )
        do {
            try store.writeStatus(status, for: id)
        } catch {
            reportOnStandardError("Cannot write status of job \(id): \(describeForUser(error))")
        }
        return outcome.exitCode
    }
}

func reportOnStandardError(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

/// Error text for the job status: the error's own description rather than Foundation's generic wording.
func describeForUser(_ error: any Error) -> String {
    if let description = (error as? any LocalizedError)?.errorDescription {
        return description
    }
    if type(of: error) is NSError.Type {
        return error.localizedDescription
    }
    return String(describing: error)
}

enum JobRunnerError: Error, CustomStringConvertible {
    case invalidWorkspaceID(String)
    case missingTestKind
    case toolFailed(command: String, exitStatus: Int32, standardError: String)

    var description: String {
        switch self {
        case .invalidWorkspaceID(let value):
            "Request names workspace \"\(value)\", which is not a valid workspace id"
        case .missingTestKind:
            "A test job needs a kind (package, unit, ui, hidden-ui or all)"
        case .toolFailed(let command, let exitStatus, let standardError):
            "\(command) failed with exit status \(exitStatus): \(standardError)"
        }
    }
}

/// How a job ended. Phases throw one to end the job early, for example when the build fails.
struct JobVerdict: Error {
    let outcome: JobOutcome
    let message: String
    var summary = ResultSummary()
}

enum JobInterruption: Error {
    case cancelled
    case terminatedBySignal
}

/// Remembers a SIGTERM and forwards it to the running child, so a cancel request ends the tool quickly.
final class TerminationSignal: @unchecked Sendable {
    private let stateLock = NSLock()
    private var childProcessID: Int32?
    private var isTerminationRequested = false
    private var signalSource: DispatchSourceSignal?

    var wasRequested: Bool {
        stateLock.withLock { isTerminationRequested }
    }

    /// Ignores SIGHUP and SIGPIPE, which would otherwise kill the runner when the SSH session goes away.
    func startListening() {
        signal(SIGHUP, SIG_IGN)
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        source.setEventHandler { [self] in requestTermination() }
        source.resume()
        stateLock.withLock { signalSource = source }
    }

    func stopListening() {
        stateLock.withLock {
            signalSource?.cancel()
            signalSource = nil
        }
        signal(SIGTERM, SIG_DFL)
    }

    func childDidLaunch(processID: Int32) {
        stateLock.withLock {
            childProcessID = processID
            if isTerminationRequested { kill(processID, SIGTERM) }
        }
    }

    func childDidExit() {
        stateLock.withLock { childProcessID = nil }
    }

    private func requestTermination() {
        stateLock.withLock {
            isTerminationRequested = true
            if let childProcessID { kill(childProcessID, SIGTERM) }
        }
    }
}

private extension JobOutcome {
    var terminalState: JobState {
        switch self {
        case .passed, .testsFailed, .buildFailed, .lockTimeout: .finished
        case .error: .failed
        case .cancelled: .cancelled
        }
    }
}

/// The state of one run of a job. Single-threaded: only the signal handler runs elsewhere.
final class JobExecution {
    private static let waitingLogIntervalSeconds: TimeInterval = 60

    let id: JobID
    let request: JobRequest
    let workspaceID: WorkspaceID
    let paths: MacTestPaths
    let tools: any ToolRunning
    let now: @Sendable () -> Date
    let lockPollInterval: TimeInterval
    let store: JobStore
    let workspaces: WorkspaceStore
    let locks: LockTable
    let layout: WorkspaceLayout
    let termination = TerminationSignal()
    let simulatorPoolConfiguration: SimulatorPoolConfiguration
    let readFreeBytes: @Sendable (URL) throws -> Int
    let desktop: DesktopPreparation
    let processCheckInterval: TimeInterval
    let compileTimeLimit: TimeInterval
    let sessionID: Int32?

    private var lastWaitingMessage: String?
    private var lastWaitingLogDate: Date?
    /// The temp folder of the tools run now; nil outside the locks that give the job one.
    var temporaryFolder: TemporaryFolder?

    init(id: JobID, request: JobRequest, workspaceID: WorkspaceID, runner: JobRunner) {
        self.id = id
        self.request = request
        self.workspaceID = workspaceID
        self.paths = runner.paths
        self.tools = runner.tools
        self.now = runner.now
        self.lockPollInterval = runner.lockPollInterval
        self.simulatorPoolConfiguration = runner.simulatorPoolConfiguration
        self.readFreeBytes = runner.readFreeBytes
        self.desktop = runner.desktop
        self.processCheckInterval = runner.processCheckInterval
        self.compileTimeLimit = runner.compileTimeLimit
        self.sessionID = runner.sessionID
        self.store = JobStore(paths: runner.paths)
        self.workspaces = WorkspaceStore(paths: runner.paths)
        self.locks = LockTable(paths: runner.paths)
        self.layout = workspaces.layout(for: workspaceID)
    }

    var resultsDirectory: URL { layout.resultsDirectory(for: id) }

    var simulatorPool: SimulatorPool {
        SimulatorPool(
            configuration: simulatorPoolConfiguration,
            tools: tools,
            log: log,
            isOwnerAlive: { [paths] in $0.isAlive(in: paths) }
        )
    }

    func run() -> Int32 {
        termination.startListening()
        defer { termination.stopListening() }

        let verdict: JobVerdict
        do {
            verdict = try execute()
        } catch {
            verdict = makeVerdict(for: error)
        }
        return finish(verdict)
    }

    private func execute() throws -> JobVerdict {
        try paths.createDirectories()
        try FileManager.default.createDirectory(at: resultsDirectory, withIntermediateDirectories: true)
        try throwIfInterrupted()

        let workspaceLock = try acquireLock([locks.workspaceLock(workspaceID: workspaceID.rawValue)])
        defer { workspaceLock.release() }
        // A package job that was killed left its test processes running, which can fail a job of any kind.
        stopLeftoverScratchTests()
        try workspaces.recordJobStarted(workspaceID, at: now())
        if request.clean == true { try moveDerivedDataToTrash() }
        try setState(.building, "Resolving project")

        let projectDirectory = try resolveProjectDirectory()
        switch (request.action, request.kind) {
        case (.build, _):
            return try runBuild(of: resolveXcodeProject(in: projectDirectory))
        case (.test, .package?):
            return try runPackageTests(in: projectDirectory)
        case (.test, .hiddenUI?):
            return try runHiddenUITests(of: resolveXcodeProject(in: projectDirectory))
        case (.test, let kind?):
            return try runXcodeTests(of: resolveXcodeProject(in: projectDirectory), kind: kind)
        case (.test, nil):
            throw JobRunnerError.missingTestKind
        }
    }

    func makeVerdict(for error: any Error) -> JobVerdict {
        switch error {
        case let verdict as JobVerdict:
            return verdict
        case let LockError.timedOut(lockName, holder):
            let holderDetails = holder.map { ": held by \($0.summary)" } ?? ""
            let message = "Gave up after \(request.lockWaitSeconds) s waiting for \(lockName)\(holderDetails)"
            return JobVerdict(outcome: .lockTimeout, message: message)
        case JobInterruption.cancelled:
            return JobVerdict(outcome: .cancelled, message: "Cancelled")
        case JobInterruption.terminatedBySignal:
            return JobVerdict(outcome: .error, message: "Runner stopped by SIGTERM")
        default:
            return JobVerdict(outcome: .error, message: describeForUser(error))
        }
    }

    // MARK: - Recording

    func log(_ text: String) {
        do {
            try store.appendLog("[mac-run] \(text)", to: id)
        } catch {
            reportOnStandardError("Cannot write to log of job \(id): \(describeForUser(error)): \(text)")
        }
    }

    func setState(_ state: JobState, _ message: String, waitingFor: [String]? = nil) throws {
        try store.writeStatus(
            JobStatus(state: state, message: message, updatedAt: now(), waitingFor: waitingFor), for: id)
    }

    /// For steps whose failure must not end the job: the failure is logged and the result is nil.
    @discardableResult
    func attempt<Value>(_ activity: String, _ body: () throws -> Value) -> Value? {
        do {
            return try body()
        } catch {
            log("Could not \(activity): \(describeForUser(error))")
            return nil
        }
    }

    /// Every path ends here, so a returned runner never leaves a non-terminal status behind.
    private func finish(_ verdict: JobVerdict) -> Int32 {
        var verdict = verdict
        verdict.summary.logExcerpt = readLogExcerpt()
        let finishedAt = now()

        do {
            try ContractJSON.write(verdict.summary, to: resultsDirectory.appending(path: "summary.json"))
            let result = JobResult(
                outcome: verdict.outcome,
                exitCode: verdict.outcome.exitCode,
                resultsDirectory: resultsDirectory.path,
                finishedAt: finishedAt
            )
            try store.writeResult(result, for: id)
        } catch {
            verdict = JobVerdict(outcome: .error, message: describeForUser(error), summary: verdict.summary)
        }

        let state = verdict.outcome.terminalState
        attempt("write the final status") {
            try store.writeStatus(
                JobStatus(
                    state: state,
                    message: verdict.message,
                    updatedAt: finishedAt,
                    outcome: verdict.outcome,
                    exitCode: verdict.outcome.exitCode
                ),
                for: id
            )
        }
        attempt("record the result in the workspace") {
            try workspaces.recordJobFinished(
                workspaceID,
                result: LastJobResult(
                    jobID: id.rawValue,
                    action: request.action,
                    platform: request.platform,
                    kind: request.kind,
                    outcome: verdict.outcome,
                    finishedAt: finishedAt
                )
            )
        }
        log("Job \(id) \(state.rawValue): \(verdict.outcome.rawValue)")
        return verdict.outcome.exitCode
    }

    private func readLogExcerpt() -> [String] {
        let wholeLog = attempt("read the job log") {
            try store.readLog(id, fromOffset: 0, maxBytes: Int.max).text
        }
        return ResultParsing.logExcerpt(fromLog: wholeLog ?? "")
    }

    // MARK: - Interruption

    func throwIfInterrupted() throws {
        if store.isCancelRequested(id) { throw JobInterruption.cancelled }
        if termination.wasRequested { throw JobInterruption.terminatedBySignal }
    }

    // MARK: - Running tools

    /// Runs a compile, under the build lock. At the time limit, on a cancel or on SIGTERM every process of the job
    /// is stopped before this returns, so none outlives the lock.
    func runCompile(_ executablePath: String, _ arguments: [String], in directory: URL) throws -> Int32 {
        let compileGuard = CompileGuard(
            processes: JobProcesses(desktop: desktop, sessionID: sessionID, directories: [layout.derivedDataDirectory]),
            timeLimit: compileTimeLimit, interval: processCheckInterval,
            isStopRequested: { [store, id, termination] in store.isCancelRequested(id) || termination.wasRequested })
        return try runLogged(executablePath, arguments, in: directory, compileGuard: compileGuard)
    }

    /// Appends the tool's output to the job log, or to `outputFile`, and returns its exit status. A cancel wins
    /// over the memory limit of `memoryGuard` and the time limit of `compileGuard`, which win over `timeoutSeconds`.
    func runLogged(
        _ executablePath: String, _ arguments: [String], in directory: URL?, timeoutSeconds: TimeInterval? = nil,
        memoryGuard: TestMemoryGuard? = nil, compileGuard: CompileGuard? = nil, outputFile: URL? = nil
    ) throws -> Int32 {
        let toolName = URL(filePath: executablePath).lastPathComponent
        log("Running \(toolName) \(arguments.first ?? "")")
        memoryGuard?.start()
        compileGuard?.start()
        let exitStatus = Result {
            try tools.runAppendingOutput(
                executablePath,
                arguments,
                currentDirectory: directory,
                logFile: outputFile ?? store.files(for: id).log,
                timeoutSeconds: timeoutSeconds,
                additionalEnvironment: temporaryFolder?.environment ?? [:],
                onLaunch: { [termination] in
                    termination.childDidLaunch(processID: $0)
                    memoryGuard?.toolDidLaunch(processID: $0)
                    compileGuard?.toolDidLaunch(processID: $0)
                }
            )
        }
        let breach = memoryGuard?.stop()
        let compileStop = compileGuard?.stop()
        termination.childDidExit()
        breach?.stopLines.forEach(log)
        compileStop?.stopLines.forEach(log)
        try throwIfInterrupted()
        if let breach {
            let wholeLog = attempt("read the job log") { try store.readLog(id, fromOffset: 0, maxBytes: Int.max).text }
            throw JobVerdict(
                outcome: .testsFailed, message: breach.message(runningTest: wholeLog.flatMap(TestMemoryGuard.runningTest)))
        }
        if compileStop?.isOverTimeLimit == true {
            let minutes = Int(compileTimeLimit / 60)
            throw JobVerdict(outcome: .buildFailed, message: "The build was stopped after \(minutes) minutes")
        }
        return try exitStatus.get()
    }

    /// Returns standard output of a tool that must succeed.
    func captureOutput(_ executablePath: String, _ arguments: [String], in directory: URL? = nil) throws -> Data {
        let output = try tools.run(
            executablePath, arguments, currentDirectory: directory, timeoutSeconds: nil,
            additionalEnvironment: temporaryFolder?.environment ?? [:])
        guard output.exitStatus == 0 else {
            throw JobRunnerError.toolFailed(
                command: ([URL(filePath: executablePath).lastPathComponent] + arguments.prefix(2)).joined(separator: " "),
                exitStatus: output.exitStatus,
                standardError: String(decoding: output.standardError.suffix(500), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return output.standardOutput
    }

    // MARK: - Locks

    /// Waits in the line for the first free lock of `candidates` until `submittedAt + lockWaitSeconds`.
    func acquireLock(_ candidates: [NamedLock]) throws -> HeldLock {
        let holder = LockHolder(jobID: id.rawValue, client: request.client, since: now())
        let deadline = request.submittedAt.addingTimeInterval(TimeInterval(request.lockWaitSeconds))
        let waiter = LockWaiter(
            owner: .job(id: id.rawValue), client: request.client, submittedAt: request.submittedAt, lockNames: candidates.map(\.name))
        defer { forgetWaitingReports() }

        let startedWaiting = now()
        let heldLock = try LockLine(paths: paths, now: now).acquire(
            candidates,
            as: waiter,
            holder: holder,
            deadline: deadline,
            pollInterval: lockPollInterval,
            onWaiting: { try reportWaiting(at: $0, for: candidates) }
        )
        log(heldLock.lock.tookMessage(at: now(), waitingSince: startedWaiting))
        return heldLock
    }

    private func reportWaiting(at place: WaitingPlace, for candidates: [NamedLock]) throws {
        try throwIfInterrupted()
        let message = place.waitingMessage(for: candidates)
        if message != lastWaitingMessage {
            lastWaitingMessage = message
            attempt("write the waiting status") {
                try setState(.waitingForLock, message, waitingFor: candidates.map(\.name))
            }
        }
        let moment = now()
        let isLogDue = lastWaitingLogDate.map { moment.timeIntervalSince($0) >= Self.waitingLogIntervalSeconds } ?? true
        if isLogDue {
            lastWaitingLogDate = moment
            log(message)
        }
    }

    private func forgetWaitingReports() {
        lastWaitingMessage = nil
        lastWaitingLogDate = nil
    }
}
