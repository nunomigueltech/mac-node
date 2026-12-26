import Foundation
import Testing

@testable import MacRunCore

@Suite struct TestMemoryGuardTests {
    private static let gigabyte: UInt64 = 1 << 30

    private let events = EventLog()
    private let desktop: FakeDesktop

    init() {
        desktop = FakeDesktop(eventLog: events)
    }

    private func process(_ name: String, _ pid: Int32, startedAt: UInt64 = 1) -> RunningProcess {
        RunningProcess(name: name, pid: pid, executablePath: "/usr/bin/\(name)", startedAt: startedAt)
    }

    /// Watches until something is killed, for at most a second, with the tool as process 800.
    private func watch(
        simulatorUDID: String? = nil, isWatchingTestDaemon: Bool = false, afterLaunch: () -> Void = {}
    ) -> MemoryBreach? {
        let memoryGuard = TestMemoryGuard(
            desktop: desktop.preparation, directories: [URL(filePath: "/scratch")], simulatorUDID: simulatorUDID,
            isWatchingTestDaemon: isWatchingTestDaemon, interval: 0.01)
        memoryGuard.toolDidLaunch(processID: 800)
        afterLaunch()
        memoryGuard.start()
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline && kills.isEmpty { Thread.sleep(forTimeInterval: 0.01) }
        return memoryGuard.stop()
    }

    private var kills: [String] { events.events.filter { $0.hasPrefix("force") } }

    @Test(arguments: [true, false])
    func testmanagerdIsKilledOnlyWhileWatched(isWatchingTestDaemon: Bool) {
        let daemon = RunningProcess(name: "testmanagerd", pid: 9461, executablePath: TestMemoryGuard.testDaemonPath)
        desktop.setProcesses([process("xcodebuild", 800), daemon])
        desktop.setFootprints([9461: 5 * Self.gigabyte])

        let breach = watch(isWatchingTestDaemon: isWatchingTestDaemon)

        #expect((breach?.process.pid == 9461) == isWatchingTestDaemon)
        #expect(kills == (isWatchingTestDaemon ? ["force 800", "force 9461"] : []))
    }

    @Test func watchesWhatTheToolStartedThoughItNamesNoFolderOfTheJob() {
        desktop.setProcesses([process("xcodebuild", 800), process("xctest", 801)])
        desktop.setParentPIDs([801: 800, 800: 1])
        desktop.setFootprints([801: 5 * Self.gigabyte])

        #expect(watch()?.process.pid == 801)
        #expect(kills == ["force 800", "force 801"])
    }

    @Test func leavesACompilerTheToolStarted() {
        desktop.setProcesses([process("xcodebuild", 800), process("swift-frontend", 801)])
        desktop.setParentPIDs([801: 800])
        desktop.setFootprints([801: 5 * Self.gigabyte])

        #expect(watch() == nil)
        #expect(kills == [])
    }

    @Test func watchesTheTestRunnerOfItsSimulatorAndOfNoOther() {
        desktop.setProcesses([
            process("launchd_sim", 900), process("xctest", 901), process("launchd_sim", 950), process("xctest", 951),
        ])
        desktop.setParentPIDs([901: 900, 951: 950])
        desktop.setLaunchArguments([
            900: ["launchd_sim", "/sims/COPY-1/data/var/run/launchd_bootstrap.plist"],
            950: ["launchd_sim", "/sims/COPY-2/data/var/run/launchd_bootstrap.plist"],
        ])
        desktop.setFootprints([901: 5 * Self.gigabyte, 951: 5 * Self.gigabyte])

        #expect(watch(simulatorUDID: "COPY-1")?.process.pid == 901)
        #expect(kills == ["force 901"])
    }

    @Test func leavesAProcessThatTookTheToolsId() {
        desktop.setProcesses([process("xcodebuild", 800)])
        let offender = RunningProcess(name: "helper", pid: 700, executablePath: "/scratch/helper")
        desktop.setFootprints([700: 5 * Self.gigabyte])

        _ = watch { desktop.setProcesses([process("Finder", 800, startedAt: 2), offender]) }

        #expect(kills == ["force 700"])
    }

    @Test func namesTheLastTestThatStartedAndDidNotEnd() {
        let log = """
            Test Case '-[UITests.AuditTests testAudit]' started.
            Test Case '-[UITests.AuditTests testOther]' started.
            Test Case '-[UITests.AuditTests testOther]' passed (1.0 seconds).
            """

        #expect(TestMemoryGuard.runningTest(inLog: log) == "-[UITests.AuditTests testAudit]")
        #expect(TestMemoryGuard.runningTest(inLog: "Compiling") == nil)
    }
}
