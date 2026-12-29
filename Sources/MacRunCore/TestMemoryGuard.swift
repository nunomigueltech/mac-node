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
///
/// The test processes are those running from `directories`, those the tool started other than compilers, and,
/// with `simulatorUDID`, the `xctest` processes of that simulator.
final class TestMemoryGuard: @unchecked Sendable {
    static let testDaemonPath = "/usr/libexec/testmanagerd"
    static let compilerNames: Set<String> = [
        "swift-frontend", "swift-driver", "swift-package", "clang", "ld", "SWBBuildService",
    ]

    private let desktop: DesktopPreparation
    private let directories: [URL]
    private let simulatorUDID: String?
    private let isWatchingTestDaemon: Bool
    private let interval: TimeInterval
    /// Serial, so that `stop` waits for a check that is under way.
    private let queue = DispatchQueue(label: "mac-run.test-memory-guard")
    private var timer: DispatchSourceTimer?
    /// The tool as it was at its launch.
    private var toolProcess: RunningProcess?
    private var breach: MemoryBreach?

    init(
        desktop: DesktopPreparation, directories: [URL], simulatorUDID: String?, isWatchingTestDaemon: Bool,
        interval: TimeInterval
    ) {
        self.desktop = desktop
        self.directories = directories
        self.simulatorUDID = simulatorUDID
        self.isWatchingTestDaemon = isWatchingTestDaemon
        self.interval = interval
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [self] in checkOnce() }
        timer.resume()
        self.timer = timer
    }

    func toolDidLaunch(processID: Int32) {
        queue.sync { toolProcess = desktop.readProcesses().first { $0.pid == processID } }
    }

    /// The breach so far, for work that no single tool run covers.
    func findBreach() -> MemoryBreach? {
        queue.sync { breach }
    }

    /// Ends the watch and returns the breach, if there was one.
    func stop() -> MemoryBreach? {
        timer?.cancel()
        timer = nil
        return queue.sync { breach }
    }

    private func checkOnce() {
        guard breach == nil else { return }
        let testProcesses = findTestProcesses()
        var watched = testProcesses
        if isWatchingTestDaemon {
            watched += desktop.readProcesses().filter { $0.executablePath == Self.testDaemonPath }
        }
        let offender = watched.lazy
            .compactMap { process in self.desktop.readFootprintBytes(process.pid).map { (process: process, bytes: $0) } }
            .first { $0.bytes > testProcessMemoryLimitBytes }
        guard let offender else { return }

        killTool()
        // The test processes were listed while the tool still ran: the ones it started are no longer under it.
        var targets = testProcesses
        for process in desktop.findProcesses(runningFrom: directories) + [offender.process]
        where !targets.contains(process) {
            targets.append(process)
        }
        let survivors = Set(desktop.forceStop(targets, findProcesses: desktop.readProcesses))
        breach = MemoryBreach(
            process: offender.process, footprintBytes: offender.bytes,
            isStopped: !survivors.contains(offender.process),
            stopLines: targets.map {
                "\(DesktopPreparation.describeStop(of: $0, survivors: survivors)) at the test memory limit"
            })
    }

    /// The tool, unless it has ended: a later process with its id started at another time.
    private func findRunningTool(among processes: [RunningProcess]) -> RunningProcess? {
        guard let toolProcess else { return nil }
        return processes.first { $0.pid == toolProcess.pid && $0.startedAt == toolProcess.startedAt }
    }

    private func killTool() {
        if let tool = findRunningTool(among: desktop.readProcesses()) { desktop.forceQuit(tool.pid) }
    }

    private func findTestProcesses() -> [RunningProcess] {
        let processes = desktop.readProcesses()
        var found = desktop.findProcesses(runningFrom: directories)
        for process in findToolDescendants(among: processes) + findSimulatorTestRunners(among: processes)
        where !found.contains(process) {
            found.append(process)
        }
        return found
    }

    /// A unit test bundle without a host app runs on macOS in an `xctest` that names no folder of the job.
    private func findToolDescendants(among processes: [RunningProcess]) -> [RunningProcess] {
        guard let tool = findRunningTool(among: processes) else { return [] }
        return desktop.findDescendants(of: tool.pid, among: processes).filter { !Self.compilerNames.contains($0.name) }
    }

    /// In a simulator such an `xctest` is started by the simulator's `launchd_sim`, not by the tool.
    private func findSimulatorTestRunners(among processes: [RunningProcess]) -> [RunningProcess] {
        guard let simulatorUDID else { return [] }
        return processes
            .filter { process in
                process.name == "launchd_sim"
                    && desktop.readLaunchArguments(process.pid).contains { $0.contains(simulatorUDID) }
            }
            .flatMap { desktop.findDescendants(of: $0.pid, among: processes) }
            .filter { $0.name == "xctest" }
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

// MARK: - Jobs

extension JobExecution {
    func makeTestMemoryGuard(
        watching directories: [URL], simulatorUDID: String? = nil, isWatchingTestDaemon: Bool = false
    ) -> TestMemoryGuard {
        TestMemoryGuard(
            desktop: desktop, directories: directories, simulatorUDID: simulatorUDID,
            isWatchingTestDaemon: isWatchingTestDaemon, interval: processCheckInterval)
    }

    /// testmanagerd lives on from one job to the next, so one that is over the limit before this job's tests start
    /// is stopped without failing the job.
    func stopOversizedTestDaemon() {
        let oversized = desktop.readProcesses().filter {
            $0.executablePath == TestMemoryGuard.testDaemonPath
                && desktop.readFootprintBytes($0.pid) ?? 0 > testProcessMemoryLimitBytes
        }
        guard !oversized.isEmpty else { return }
        let survivors = Set(desktop.forceStop(oversized, findProcesses: desktop.readProcesses))
        for daemon in oversized {
            let stop = DesktopPreparation.describeStop(of: daemon, survivors: survivors)
            log("\(stop), over the test memory limit before the tests")
        }
    }
}
