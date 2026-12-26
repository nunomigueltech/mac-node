import CoreGraphics
import Foundation
import Testing
import UICore

@testable import MacRunCore

@Suite struct DesktopPreparationTests {
    private let terminal = makeDesktopApp("Terminal", pid: 996)
    private let settings = makeDesktopApp("System Settings", pid: 17843)

    @Test func choosesRegularAppsWithAVisibleWindowIncludingFinderAndSkipsTheRest() {
        let finder = makeDesktopApp("Finder", pid: 1, bundleID: DesktopPreparation.finderBundleID)
        let apps = [
            finder, terminal, makeDesktopApp("Hidden", pid: 2, isHidden: true),
            makeDesktopApp("Windowless", pid: 5, hasOnScreenWindow: false),
            makeDesktopApp("Agent", pid: 3, isRegular: false), makeDesktopApp("Fixture", pid: 4, bundleID: "dev.macnode.fixture"),
        ]

        let chosen = DesktopPreparation.chooseAppsToHide(from: apps, keeping: "dev.macnode.fixture")

        #expect(chosen.map(\.pid) == [1, 996])
        #expect(DesktopPreparation.chooseAppsToHide(from: apps, keeping: nil).map(\.pid) == [1, 996, 4])
    }

    @Test func namesEveryAppThatHasMoreWindowsAfterTheTests() {
        let before = ["Finder": 1, "Safari": 2, "Notes": 1]
        let after = ["Finder": 3, "Safari": 2, "Notes": 0, "Preview": 1]

        #expect(
            DesktopPreparation.describeWindowsLeftOpen(before: before, after: after)
                == "Windows left open by the tests: Finder +2, Preview +1")
    }

    @Test func saysNothingWhenNoAppHasMoreWindows() {
        #expect(DesktopPreparation.describeWindowsLeftOpen(before: ["Finder": 2], after: ["Finder": 1]) == nil)
        #expect(DesktopPreparation.describeWindowsLeftOpen(before: [:], after: [:]) == nil)
    }

    @Test func logsWhatWasHiddenAndWhatCouldNotBe() {
        let events = EventLog()
        let desktop = FakeDesktop(apps: [terminal, settings], eventLog: events)
        desktop.setStubbornPIDs([17843])
        var logged: [String] = []

        desktop.preparation.hideOtherApps(except: nil) { logged.append($0) }

        #expect(logged == ["Hid Terminal (pid 996)", "Could not hide System Settings (pid 17843)"])
        #expect(events.events == ["hide 996", "hide 17843", "pause"])
    }

    @Test func trustsTheAppOverAStaleAppListWhenCheckingWhatWasHidden() {
        let desktop = FakeDesktop(apps: [terminal], eventLog: EventLog())
        var preparation = desktop.preparation
        let staleApps = [terminal]
        preparation.readApps = { staleApps }
        var logged: [String] = []

        preparation.hideOtherApps(except: nil) { logged.append($0) }

        #expect(logged == ["Hid Terminal (pid 996)"])
    }

    @Test func countsAnAppThatExitedMeanwhileAsHidden() {
        let desktop = FakeDesktop(apps: [terminal], eventLog: EventLog())
        var preparation = desktop.preparation
        preparation.isAppHidden = { _ in true }
        var logged: [String] = []

        preparation.hideOtherApps(except: nil) { logged.append($0) }

        #expect(logged == ["Hid Terminal (pid 996)"])
    }

    @Test func logsOneLineForEveryAppHidden() {
        let desktop = FakeDesktop(apps: [terminal, settings], eventLog: EventLog())
        var logged: [String] = []

        desktop.preparation.hideOtherApps(except: nil) { logged.append($0) }

        #expect(logged == ["Hid Terminal (pid 996), System Settings (pid 17843)"])
    }

    @Test func logsNothingAndDoesNotWaitWhenThereIsNothingToHide() {
        let events = EventLog()
        var logged: [String] = []

        FakeDesktop(apps: [makeDesktopApp("Hidden", pid: 2, isHidden: true)], eventLog: events).preparation
            .hideOtherApps(except: nil) { logged.append($0) }

        #expect(logged.isEmpty)
        #expect(events.events.isEmpty)
    }

    @Test func failsNamingTheSystemDialogAndWhoMustAnswerIt() {
        let desktop = FakeDesktop(eventLog: EventLog())
        desktop.setSystemDialogs([makePrivacyDialog()])

        #expect(throws: CommandLineError.internalFailure(
            "A system dialog (UserNotificationCenter) is on builder's desktop at 100,200 400x300; someone at the Mac must answer it (for macui's screen-capture alert: Allow). Nothing was clicked.")) { try desktop.preparation.requireNoSystemDialog() }
    }

    @Test func passesWhenNoSystemDialogIsOnScreen() throws {
        try FakeDesktop(eventLog: EventLog()).preparation.requireNoSystemDialog()
    }

    @Test func matchesTheOutOfMemoryWindowAndNoOtherLoginwindowWindow() {
        let window = { (owner: String, layer: Int, width: Int, height: Int) -> [String: Any] in
            [
                kCGWindowOwnerName as String: owner, kCGWindowLayer as String: layer,
                kCGWindowBounds as String: CGRect(x: 299, y: 408, width: width, height: height).dictionaryRepresentation,
            ]
        }

        let dialogs = DesktopPreparation.chooseSystemDialogs(from: [
            window("loginwindow", 8, 500, 500), window("loginwindow", 8, 64, 64), window("Finder", 8, 392, 458),
            window("loginwindow", 8, 392, 458), window("loginwindow", 0, 390, 460),
        ])

        #expect(dialogs.map(\.frame) == [
            Frame(x: 299, y: 408, width: 392, height: 458), Frame(x: 299, y: 408, width: 390, height: 460),
        ])
    }

    @Test func failsNamingTheOutOfMemoryWindowAndThatTheOwnerMustCloseIt() {
        let desktop = FakeDesktop(eventLog: EventLog())
        desktop.setSystemDialogs([SystemDialog(ownerName: "loginwindow", frame: Frame(x: 299, y: 408, width: 392, height: 458))])

        #expect(throws: CommandLineError.internalFailure(
            "A loginwindow dialog, normally the out-of-memory window \"Force Quit Applications\", is on builder's desktop at 299,408 392x458; the owner must close it at the Mac. Nothing was clicked.")) {
            try desktop.preparation.requireNoSystemDialog()
        }
    }

    // MARK: stopping processes

    private let hung = RunningProcess(name: "helper", pid: 86249, executablePath: "/scratch/helper", startedAt: 1)

    private func stop(_ desktop: DesktopPreparation) -> [String] {
        var logged: [String] = []
        desktop.stopProcesses(inside: URL(filePath: "/scratch")) { logged.append($0) }
        return logged
    }

    @Test func killsAProcessThatDoesNotQuitAndSaysItStopped() {
        let events = EventLog()
        let desktop = FakeDesktop(eventLog: events)
        desktop.setProcesses([hung], unquittablePIDs: [86249])

        #expect(stop(desktop.preparation) == ["Stopped helper (pid 86249), still running from scratch"])
        #expect(events.events.contains("force 86249"))
    }

    @Test func saysWhenAProcessCouldNotBeStopped() {
        let desktop = FakeDesktop(eventLog: EventLog())
        desktop.setProcesses([hung], unquittablePIDs: [86249])
        desktop.setUnkillablePIDs([86249])

        #expect(stop(desktop.preparation) == ["Could not stop helper (pid 86249), still running from scratch"])
    }

    @Test func leavesAProcessThatTookTheIdOfOneAskedToQuit() {
        let events = EventLog()
        let desktop = FakeDesktop(eventLog: events)
        desktop.setProcesses([hung], unquittablePIDs: [86249])
        let later = RunningProcess(name: "helper", pid: 86249, executablePath: "/scratch/helper", startedAt: 2)
        desktop.setQuitObserver { [desktop] _ in desktop.setProcesses([later], unquittablePIDs: [86249]) }

        _ = stop(desktop.preparation)

        #expect(!events.events.contains("force 86249"))
    }

    // MARK: doctor

    @Test func doctorPassesWithOnlyFinderOrHiddenAppsVisible() {
        let finder = makeDesktopApp("Finder", pid: 1, bundleID: DesktopPreparation.finderBundleID)
        let apps = [finder, makeDesktopApp("Hidden", pid: 2, isHidden: true)]

        #expect(DoctorEvaluation.evaluateDesktop(apps: apps, systemDialogs: []).isEmpty)
    }

    @Test func doctorWarnsAboutVisibleAppsAndAboutASystemDialogSeparately() {
        let dialog = SystemDialog(ownerName: "UserNotificationCenter", frame: Frame(x: 0, y: 0, width: 10, height: 10))

        let problems = DoctorEvaluation.evaluateDesktop(apps: [terminal, settings], systemDialogs: [dialog])

        #expect(problems.map(\.status) == [.warn, .warn])
        #expect(problems.map(\.detail) == [
            "Terminal, System Settings are visible on builder's desktop; macOS UI test runs and sessions hide them",
            DesktopPreparation.describeUnanswerableDialog(dialog),
        ])
        #expect(DoctorEvaluation.evaluateDesktop(apps: [terminal], systemDialogs: []).first?.detail.hasPrefix("Terminal is visible") == true)
    }

    // MARK: Stopping what the tests left running

    private let stage = URL(fileURLWithPath: "/stage/ws1", isDirectory: true)
    private let leftOver = RunningProcess(name: "Fixture", pid: 22469, executablePath: "/stage/ws1/Debug/Fixture.app/Contents/MacOS/Fixture")

    @Test func stopsOnlyProcessesInsideTheStageAndSaysSo() {
        let outside = RunningProcess(name: "Fixture", pid: 7, executablePath: "/Applications/Fixture.app/Contents/MacOS/Fixture")
        let sibling = RunningProcess(name: "Other", pid: 8, executablePath: "/stage/ws10/Debug/Other.app/Contents/MacOS/Other")
        let events = EventLog()
        let desktop = FakeDesktop(eventLog: events)
        desktop.setProcesses([leftOver, outside, sibling])
        var logged: [String] = []

        desktop.preparation.stopProcesses(inside: stage) { logged.append($0) }

        #expect(events.events == ["quit 22469"])
        #expect(logged == ["Stopped Fixture (pid 22469), still running from ws1"])
    }

    @Test func logsAndQuitsNothingWhenNothingIsLeftRunning() {
        let events = EventLog()
        let desktop = FakeDesktop(eventLog: events)
        desktop.setProcesses([RunningProcess(name: "Terminal", pid: 996, executablePath: "/System/Terminal")])
        var logged: [String] = []

        desktop.preparation.stopProcesses(inside: stage) { logged.append($0) }

        #expect(events.events.isEmpty)
        #expect(logged.isEmpty)
    }

    @Test func forcesAProcessThatIgnoresTheRequestAfterTheGracePeriod() {
        let events = EventLog()
        let desktop = FakeDesktop(eventLog: events)
        desktop.setProcesses([leftOver], unquittablePIDs: [22469])
        var logged: [String] = []

        desktop.preparation.stopProcesses(inside: stage) { logged.append($0) }

        let pauses = events.events.filter { $0 == "pause" }.count
        #expect(Double(pauses) * DesktopPreparation.quitPollSeconds >= DesktopPreparation.quitGraceSeconds)
        #expect(events.events.first == "quit 22469")
        #expect(events.events.last == "force 22469")
        #expect(logged.count == 1)
    }

    @Test func readsTheLaunchPathFromProcessArguments() {
        let launchPath = "/stage/sessions/s1/app/MacNodeFixture.app/Contents/MacOS/MacNodeFixture"
        let argumentCount: [UInt8] = [1, 0, 0, 0]
        let arguments = argumentCount + Array(launchPath.utf8) + [0, 0] + Array("MacNodeFixture".utf8) + [0]

        #expect(DesktopPreparation.launchPath(fromProcessArguments: arguments) == launchPath)
    }

    @Test func readsTheArgumentsAndNotTheEnvironmentFromProcessArguments() {
        let argumentCount: [UInt8] = [2, 0, 0, 0]
        let pathAndPadding = Array("/usr/bin/xctest".utf8) + [0, 0, 0]
        let arguments = Array("xctest".utf8) + [0] + Array("/scratch/A.xctest".utf8) + [0]
        let environment = Array("HOME=/Users/builder".utf8) + [0]

        #expect(
            DesktopPreparation.launchArguments(
                fromProcessArguments: argumentCount + pathAndPadding + arguments + environment)
                == ["xctest", "/scratch/A.xctest"])
    }

    @Test func stopsOnlyTheProcessesStartedWithAPathInsideTheFolder() {
        let events = EventLog()
        let desktop = FakeDesktop(eventLog: events)
        desktop.setProcesses(
            [
                RunningProcess(name: "xctest", pid: 1, executablePath: "/usr/bin/xctest"),
                RunningProcess(name: "xctest", pid: 2, executablePath: "/usr/bin/xctest"),
                RunningProcess(name: "sleep", pid: 3, executablePath: "/bin/sleep"),
            ], unquittablePIDs: [1])
        desktop.setLaunchArguments([
            1: ["xctest", "/ws/a/SwiftPM/Tests.xctest"],
            2: ["xctest", "/ws/a/SwiftPM-other/Tests.xctest"],
            3: ["sleep", "240"],
        ])

        desktop.preparation.stopProcesses(launchedWith: URL(filePath: "/ws/a/SwiftPM"), log: { _ in })

        #expect(events.events.filter { $0 != "pause" } == ["quit 1", "force 1"])
    }

    @Test func doesNotForceAProcessThatNoLongerMatchesAfterTheWait() {
        let events = EventLog()
        let desktop = FakeDesktop(eventLog: events)
        desktop.setProcesses([RunningProcess(name: "xctest", pid: 1, executablePath: "/usr/bin/xctest")])
        desktop.setLaunchArguments([1: ["xctest", "/ws/a/SwiftPM/Tests.xctest"]])
        var preparation = desktop.preparation
        // Another process takes the id while the first one is given time to quit.
        preparation.requestQuit = { pid in desktop.setLaunchArguments([pid: ["unrelated"]]) }

        preparation.stopProcesses(launchedWith: URL(filePath: "/ws/a/SwiftPM"), log: { _ in })

        #expect(!events.events.contains("force 1"))
    }

    @Test func readsNoLaunchPathFromEmptyProcessArguments() {
        #expect(DesktopPreparation.launchPath(fromProcessArguments: [1, 0, 0, 0, 0]) == nil)
    }
}
