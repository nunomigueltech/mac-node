import Foundation
import Testing

@testable import MacRunCore

@Suite struct DesktopPreparationTests {
    private let terminal = makeDesktopApp("Terminal", pid: 996)
    private let settings = makeDesktopApp("System Settings", pid: 17843)

    @Test func choosesVisibleRegularAppsIncludingFinderAndSkipsTheRest() {
        let finder = makeDesktopApp("Finder", pid: 1, bundleID: DesktopPreparation.finderBundleID)
        let apps = [
            finder, terminal, makeDesktopApp("Hidden", pid: 2, isHidden: true),
            makeDesktopApp("Agent", pid: 3, isRegular: false), makeDesktopApp("Fixture", pid: 4, bundleID: "dev.macnode.fixture"),
        ]

        let chosen = DesktopPreparation.chooseAppsToHide(from: apps, keeping: "dev.macnode.fixture")

        #expect(chosen.map(\.pid) == [1, 996])
        #expect(DesktopPreparation.chooseAppsToHide(from: apps, keeping: nil).map(\.pid) == [1, 996, 4])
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

    @Test func saysASystemDialogCannotBeDismissed() {
        let desktop = FakeDesktop(eventLog: EventLog())
        desktop.setSystemDialogs([SystemDialog(x: 100, y: 200, width: 400, height: 300)])
        var logged: [String] = []

        desktop.preparation.hideOtherApps(except: nil) { logged.append($0) }

        #expect(logged == [
            "A system dialog (UserNotificationCenter) is on builder's desktop at 100,200 400x300; "
                + "mac-node cannot dismiss it, and clicks under it do not reach the app"
        ])
    }

    // MARK: doctor

    @Test func doctorPassesWithOnlyFinderOrHiddenAppsVisible() {
        let finder = makeDesktopApp("Finder", pid: 1, bundleID: DesktopPreparation.finderBundleID)
        let apps = [finder, makeDesktopApp("Hidden", pid: 2, isHidden: true)]

        #expect(DoctorEvaluation.evaluateDesktop(apps: apps, systemDialogs: []).isEmpty)
    }

    @Test func doctorWarnsAboutVisibleAppsAndAboutASystemDialogSeparately() {
        let dialog = SystemDialog(x: 0, y: 0, width: 10, height: 10)

        let problems = DoctorEvaluation.evaluateDesktop(apps: [terminal, settings], systemDialogs: [dialog])

        #expect(problems.map(\.status) == [.warn, .warn])
        #expect(problems.map(\.detail) == [
            "Terminal, System Settings are visible on builder's desktop; macOS UI test runs and sessions hide them",
            "A system dialog is on builder's desktop; someone at the Mac must answer it",
        ])
        #expect(DoctorEvaluation.evaluateDesktop(apps: [terminal], systemDialogs: []).first?.detail.hasPrefix("Terminal is visible") == true)
    }
}
