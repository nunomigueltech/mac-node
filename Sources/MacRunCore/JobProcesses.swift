import Foundation

/// The processes of one job: those in the session its runner leads, those the running tool started, directly or
/// through others, and those with a path of `directories` in their launch arguments. A process that was found once
/// stays the job's, also after its parent has ended. A process is known by its pid and start time.
///
/// Not found: a process that made a session of its own, lost its parent before a look, and names no directory.
struct JobProcesses {
    private struct Identity: Hashable {
        let pid: Int32
        let startedAt: UInt64

        init(_ process: RunningProcess) {
            pid = process.pid
            startedAt = process.startedAt
        }
    }

    /// Rounds of stopping, so that what started while the earlier ones ran is stopped too.
    private static let stopRounds = 3

    let desktop: DesktopPreparation
    let sessionID: Int32?
    let directories: [URL]
    private var tool: Identity?
    private var found: Set<Identity> = []

    init(desktop: DesktopPreparation, sessionID: Int32?, directories: [URL]) {
        self.desktop = desktop
        self.sessionID = sessionID
        self.directories = directories
    }

    mutating func toolDidLaunch(processID: Int32) {
        tool = desktop.readProcesses().first { $0.pid == processID }.map(Identity.init)
    }

    /// Those running now, this process left out.
    mutating func find() -> [RunningProcess] {
        let processes = desktop.readProcesses().filter { $0.pid != getpid() }
        let members = processes.filter { process in
            let identity = Identity(process)
            return identity == tool || found.contains(identity)
                || sessionID.map { desktop.readSessionID(process.pid) == $0 } == true
        }
        let descendants = desktop.findDescendants(ofAny: Set(members.map(\.pid)), among: processes)
        found.formUnion((members + descendants).map(Identity.init))
        return processes.filter { found.contains(Identity($0)) }
    }

    /// Stops them all with the shared stop routine. Never fails: a line to `log` says what did not stop.
    mutating func stop(origin: String, log: (String) -> Void) {
        for _ in 1...Self.stopRounds {
            guard !findIncludingNamedPaths().isEmpty else { return }
            desktop.quitThenForce(origin: origin, log: log) { findIncludingNamedPaths() }
        }
    }

    private mutating func findIncludingNamedPaths() -> [RunningProcess] {
        let named = desktop.findProcesses(runningFrom: directories).filter { $0.pid != getpid() }
        found.formUnion(named.map(Identity.init))
        return find()
    }
}
