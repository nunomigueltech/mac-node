import Foundation

/// Watches a compile. At its time limit, or when the job is told to stop, it stops every process of the job. It
/// looks for them each `interval`, while their parents still live.
final class CompileGuard: @unchecked Sendable {
    struct Stop {
        let isOverTimeLimit: Bool
        /// What to say in the job log about each process that was stopped.
        let stopLines: [String]
    }

    private let timeLimit: TimeInterval
    private let interval: TimeInterval
    private let isStopRequested: @Sendable () -> Bool
    /// Serial, so that `stop` waits for a stop that is under way.
    private let queue = DispatchQueue(label: "mac-run.compile-guard")
    private var timer: DispatchSourceTimer?
    private var processes: JobProcesses
    private var deadline = DispatchTime.distantFuture
    private var isOverTimeLimit = false
    private var hasStoppedProcesses = false
    private var stopLines: [String] = []

    init(
        processes: JobProcesses, timeLimit: TimeInterval, interval: TimeInterval,
        isStopRequested: @escaping @Sendable () -> Bool
    ) {
        self.processes = processes
        self.timeLimit = timeLimit
        self.interval = interval
        self.isStopRequested = isStopRequested
    }

    func start() {
        deadline = .now() + timeLimit
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + min(interval, timeLimit), repeating: min(interval, timeLimit))
        timer.setEventHandler { [self] in checkOnce() }
        timer.resume()
        self.timer = timer
    }

    func toolDidLaunch(processID: Int32) {
        queue.sync { processes.toolDidLaunch(processID: processID) }
    }

    /// Ends the watch. A tool that a cancel ended before the next look has its processes stopped here.
    func stop() -> Stop {
        timer?.cancel()
        timer = nil
        return queue.sync {
            if !hasStoppedProcesses && isStopRequested() { stopProcesses() }
            return Stop(isOverTimeLimit: isOverTimeLimit, stopLines: stopLines)
        }
    }

    private func checkOnce() {
        guard !hasStoppedProcesses else { return }
        if isStopRequested() {
            stopProcesses()
        } else if DispatchTime.now() >= deadline {
            isOverTimeLimit = true
            stopProcesses()
        } else {
            _ = processes.find()
        }
    }

    private func stopProcesses() {
        processes.stop(origin: "a process of the build") { stopLines.append($0) }
        hasStoppedProcesses = true
    }
}
