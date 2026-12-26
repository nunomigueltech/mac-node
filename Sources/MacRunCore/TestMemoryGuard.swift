import Foundation

/// The most memory one test process may hold, testmanagerd included. The largest normal peak measured on the
/// Mac mini is 1.55 GB (testmanagerd); a runaway process takes about 1 GB a second until the 16 GB are gone.
let testProcessMemoryLimitBytes: UInt64 = 4 << 30

/// A test process that was found over the limit, and what was done about it.
struct MemoryBreach: Equatable {
    let process: RunningProcess
    let footprintBytes: UInt64
    let isStopped: Bool
    /// What to say in the job log about each process that was killed.
    let stopLines: [String]

    func message(runningTest: String?) -> String {
        let size = String(format: "%.1f", Double(footprintBytes) / Double(1 << 30))
        let fate = isStopped ? "was stopped" : "could not be stopped"
        let test = runningTest.map { "; the test running was \($0)" } ?? ""
        return "\(process.name) (pid \(process.pid)) held \(size) GB of memory, over the limit of "
            + "\(testProcessMemoryLimitBytes >> 30) GB for a test process, and \(fate)\(test)"
    }
}

/// Watches a job's test processes while a tool runs them. When one holds more than the limit, it kills the tool,
/// so that it cannot start the tests again, and then the job's test processes. testmanagerd, which launchd
/// starts again, is killed only when it is itself over the limit.
final class TestMemoryGuard: @unchecked Sendable {
    static let testDaemonPath = "/usr/libexec/testmanagerd"

    private let desktop: DesktopPreparation
    private let directories: [URL]
    private let isWatchingTestDaemon: Bool
    private let interval: TimeInterval
    private let readToolProcessID: @Sendable () -> Int32?
    /// Serial, so that `stop` waits for a check that is under way.
    private let queue = DispatchQueue(label: "mac-run.test-memory-guard")
    private var timer: DispatchSourceTimer?
    private var breach: MemoryBreach?

    init(
        desktop: DesktopPreparation, directories: [URL], isWatchingTestDaemon: Bool, interval: TimeInterval,
        readToolProcessID: @escaping @Sendable () -> Int32?
    ) {
        self.desktop = desktop
        self.directories = directories
        self.isWatchingTestDaemon = isWatchingTestDaemon
        self.interval = interval
        self.readToolProcessID = readToolProcessID
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [self] in checkOnce() }
        timer.resume()
        self.timer = timer
    }

    /// Ends the watch and returns the breach, if there was one.
    func stop() -> MemoryBreach? {
        timer?.cancel()
        timer = nil
        return queue.sync { breach }
    }

    private func checkOnce() {
        guard breach == nil else { return }
        let offender = findWatchedProcesses().lazy
            .compactMap { process in self.desktop.readFootprintBytes(process.pid).map { (process: process, bytes: $0) } }
            .first { $0.bytes > testProcessMemoryLimitBytes }
        guard let offender else { return }

        if let toolProcessID = readToolProcessID() { desktop.forceQuit(toolProcessID) }
        var targets = desktop.findProcesses(runningFrom: directories)
        if !targets.contains(offender.process) { targets.append(offender.process) }
        let survivors = desktop.forceStop(targets, findProcesses: findWatchedProcesses)
        breach = MemoryBreach(
            process: offender.process, footprintBytes: offender.bytes,
            isStopped: !survivors.contains(offender.process),
            stopLines: targets.map { target in
                let outcome = survivors.contains(target) ? "Could not stop" : "Stopped"
                return "\(outcome) \(target.name) (pid \(target.pid)) at the test memory limit"
            })
    }

    private func findWatchedProcesses() -> [RunningProcess] {
        let testProcesses = desktop.findProcesses(runningFrom: directories)
        guard isWatchingTestDaemon else { return testProcesses }
        return testProcesses + desktop.readProcesses().filter { $0.executablePath == Self.testDaemonPath }
    }

    /// The last test the log shows as started and not ended, from XCTest's and Swift Testing's lines.
    static func runningTest(inLog log: String) -> String? {
        var runningTests: [String] = []
        for line in log.split(whereSeparator: \.isNewline) {
            if let match = line.firstMatch(of: /Test [Cc]ase '(.+)' (started|passed|failed|skipped)/)
                ?? line.firstMatch(of: /^[◇✔✘➜] Test (.+?) (started|passed|failed|skipped)/)
            {
                let name = String(match.1)
                if name == "run" { continue }
                runningTests.removeAll { $0 == name }
                if match.2 == "started" { runningTests.append(name) }
            }
        }
        return runningTests.last
    }
}
