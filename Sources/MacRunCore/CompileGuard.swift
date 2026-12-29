import Foundation

/// The most one compile under the build lock may take. The slowest good build measured took 100 s.
private let compileTimeLimitSeconds: TimeInterval = 300

/// Watches a compile, looking for the job's processes each `interval` while their parents still live. It stops them
/// when the job is told to stop, and when its owner asks.
final class CompileGuard: @unchecked Sendable {
    private let interval: TimeInterval
    private let isStopRequested: @Sendable () -> Bool
    /// Serial, so that `stop` waits for a stop that is under way.
    private let queue = DispatchQueue(label: "mac-run.compile-guard")
    private var timer: DispatchSourceTimer?
    private var processes: JobProcesses
    private var hasStoppedProcesses = false
    private var stopLines: [String] = []

    init(processes: JobProcesses, interval: TimeInterval, isStopRequested: @escaping @Sendable () -> Bool) {
        self.processes = processes
        self.interval = interval
        self.isStopRequested = isStopRequested
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [self] in checkOnce() }
        timer.resume()
        self.timer = timer
    }

    func toolDidLaunch(processID: Int32) {
        queue.sync { processes.toolDidLaunch(processID: processID) }
    }

    /// Stops the job's processes now, unless they were stopped already.
    func stopBuild() {
        queue.sync { stopProcessesOnce() }
    }

    /// Ends the watch and returns what to say in the job log about each process that was stopped. A tool that a
    /// cancel ended before the next look has its processes stopped here.
    func stop() -> [String] {
        timer?.cancel()
        timer = nil
        return queue.sync {
            if isStopRequested() { stopProcessesOnce() }
            return stopLines
        }
    }

    private func checkOnce() {
        guard !hasStoppedProcesses else { return }
        if isStopRequested() {
            stopProcessesOnce()
        } else {
            _ = processes.find()
        }
    }

    private func stopProcessesOnce() {
        guard !hasStoppedProcesses else { return }
        processes.stop(origin: "a process of the build") { stopLines.append($0) }
        hasStoppedProcesses = true
    }
}

// MARK: - Jobs

extension JobExecution {
    /// Runs a compile, under the build lock. At the time limit, on a cancel or on SIGTERM the job's processes are
    /// stopped before this returns, so that they do not outlive the lock. A cancel wins over the limit.
    func runCompile(_ executablePath: String, _ arguments: [String], in directory: URL) throws -> Int32 {
        let compileGuard = CompileGuard(
            processes: JobProcesses(desktop: desktop, sessionID: sessionID, directories: [layout.derivedDataDirectory]),
            interval: processCheckInterval,
            isStopRequested: { [store, id, termination] in store.isCancelRequested(id) || termination.wasRequested })
        compileGuard.start()
        defer { compileGuard.stop().forEach(log) }
        do {
            return try runLogged(
                executablePath, arguments, in: directory, timeoutSeconds: compileTimeLimitSeconds,
                compileGuard: compileGuard)
        } catch ProcessRunnerError.timedOut {
            compileGuard.stopBuild()
            try throwIfInterrupted()
            let minutes = Int(compileTimeLimitSeconds / 60)
            throw JobVerdict(
                outcome: .buildFailed,
                message: "The build was stopped after \(minutes) minutes. You can submit the job again.")
        }
    }
}
