import Foundation
import Testing

@testable import MacRunCore

@Suite struct CompileGuardTests {
    private let events = EventLog()
    private let desktop: FakeDesktop

    init() {
        desktop = FakeDesktop(eventLog: events)
    }

    private func process(_ name: String, _ pid: Int32, startedAt: UInt64 = 1) -> RunningProcess {
        RunningProcess(name: name, pid: pid, executablePath: "/usr/bin/\(name)", startedAt: startedAt)
    }

    /// Watches the tool, process 800, of the job whose session is 700, until something is stopped or a second passes.
    private func watch(
        timeLimit: TimeInterval = 0.05, isStopRequested: Bool = false, afterLaunch: () -> Void = {}
    ) -> CompileGuard.Stop {
        let compileGuard = CompileGuard(
            processes: JobProcesses(
                desktop: desktop.preparation, sessionID: 700, directories: [URL(filePath: "/ws/DerivedData")]),
            timeLimit: timeLimit, interval: 0.01, isStopRequested: { isStopRequested })
        compileGuard.toolDidLaunch(processID: 800)
        compileGuard.start()
        Thread.sleep(forTimeInterval: 0.03)
        afterLaunch()
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline && stopped.isEmpty { Thread.sleep(forTimeInterval: 0.01) }
        return compileGuard.stop()
    }

    private var stopped: Set<String> { Set(events.events.filter { $0.hasPrefix("quit") }) }

    /// xcodebuild, its build service, a script's child whose parent has ended, and the same tools of another job.
    private func setTwoBuilds() {
        desktop.setProcesses([
            process("xcodebuild", 800), process("SWBBuildService", 801), process("sleep", 802),
            process("xcodebuild", 900), process("SWBBuildService", 901), process("sleep", 902),
        ])
        desktop.setParentPIDs([800: 700, 801: 800, 802: 1, 900: 750, 901: 900, 902: 1])
        desktop.setSessionIDs([800: 700, 801: 700, 802: 700, 900: 750, 901: 750, 902: 750])
    }

    @Test func stopsEveryProcessOfTheJobAtTheLimitAndLeavesAnotherJobsAlone() {
        setTwoBuilds()

        let stop = watch()

        #expect(stop.isOverTimeLimit)
        #expect(stopped == ["quit 800", "quit 801", "quit 802"])
        #expect(stop.stopLines.contains("Stopped sleep (pid 802), a process of the build"))
    }

    @Test func stopsTheSameProcessesOnACancelWithoutCallingItTheLimit() {
        setTwoBuilds()

        let stop = watch(timeLimit: 60, isStopRequested: true)

        #expect(!stop.isOverTimeLimit)
        #expect(stopped == ["quit 800", "quit 801", "quit 802"])
    }

    @Test func remembersAProcessThatLeftTheSessionAndThenLostItsParent() {
        desktop.setProcesses([process("xcodebuild", 800), process("daemon", 801)])
        desktop.setParentPIDs([801: 800])
        desktop.setSessionIDs([800: 700, 801: 801])

        _ = watch(timeLimit: 0.3) { desktop.setParentPIDs([801: 1]) }

        #expect(stopped == ["quit 800", "quit 801"])
    }

    @Test func stopsAProcessThatNamesTheBuildFolder() {
        desktop.setProcesses([process("xcodebuild", 800), process("tool", 850)])
        desktop.setLaunchArguments([850: ["tool", "/ws/DerivedData/Build/x"]])

        _ = watch()

        #expect(stopped == ["quit 800", "quit 850"])
    }

    @Test func stopsNothingWhenTheCompileEndsInTime() {
        setTwoBuilds()

        let compileGuard = CompileGuard(
            processes: JobProcesses(desktop: desktop.preparation, sessionID: 700, directories: []),
            timeLimit: 60, interval: 0.01, isStopRequested: { false })
        compileGuard.start()
        Thread.sleep(forTimeInterval: 0.03)

        #expect(!compileGuard.stop().isOverTimeLimit)
        #expect(events.events.isEmpty)
    }
}
