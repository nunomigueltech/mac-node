import Testing
import UICore

@testable import XCDriverCore

private let appPID: Int32 = 100
private let notificationCenterPID: Int32 = 200
private let point = Point(x: 50, y: 60)
private let everything = Frame(x: 0, y: 0, width: 1000, height: 800)

private func window(
    pid: Int32, name: String = "Other", layer: Int = 0, alpha: Double = 1, bounds: Frame = everything
) -> WindowInfo {
    WindowInfo(ownerPID: pid, ownerName: name, layer: layer, alpha: alpha, bounds: bounds)
}

private func refusal(_ body: () throws -> Void) -> String? {
    do {
        try body()
        return nil
    } catch let error as MacUIError {
        return error.exitCode == 77 || error.exitCode == 65 ? error.description : nil
    } catch {
        return nil
    }
}

private func checkWindows(_ windows: [WindowInfo]) -> String? {
    refusal {
        try DragGuard.checkNoOtherWindow(
            at: point, windows: windows, appPID: appPID, notificationCenterPID: notificationCenterPID)
    }
}

@Test func aClickCheckOnVisibleWindowsSkipsAnInvisibleWindowOfAnotherProcess() {
    let target = ExpectedTarget(pid: appPID, bundleID: "test.fixture", appPath: "/Fixture.app")
    let app = window(pid: appPID, name: "Fixture")
    func check(_ windows: [WindowInfo]) -> String? {
        refusal { try TargetGuard.checkPoint(point, windows: windows.filter(\.isVisible), expected: target) }
    }

    #expect(check([window(pid: 300, alpha: 0), app]) == nil)
    #expect(check([window(pid: 300), app]) != nil)
}

@Test func refusesAPointUnderTheDockOrAFloatingPanelInFrontOfTheApp() {
    let dock = window(pid: 300, name: "Dock", layer: 20)
    let app = window(pid: appPID, name: "Fixture")

    #expect(checkWindows([dock, app]) == "Point (50, 60) is under Dock's window")
    #expect(checkWindows([window(pid: 301, name: "Menubar", layer: 24), app]) == "Point (50, 60) is under Menubar's window")
}

@Test func acceptsAPointWhoseTopWindowIsTheAppsEvenWhenAnotherAppIsBehind() {
    #expect(checkWindows([window(pid: appPID), window(pid: 300, name: "Finder")]) == nil)
}

@Test func skipsNotificationCenterTransparentWindowsAndWindowsBelowTheNormalLayer() {
    let banners = window(pid: notificationCenterPID, name: "Notification Center", layer: 23)
    let invisible = window(pid: 300, name: "Dock", layer: 20, alpha: 0)
    let desktop = window(pid: 301, name: "Finder", layer: -2_147_483_623)

    #expect(checkWindows([banners, invisible, window(pid: appPID), desktop]) == nil)
}

@Test func skipsTheAutomationModeOverlayButStillRefusesTheDock() {
    let overlay = window(pid: 400, name: "AutomationModeUI", layer: 25)
    let dock = window(pid: 300, name: "Dock", layer: 20)

    #expect(checkWindows([overlay, window(pid: appPID)]) == nil)
    #expect(checkWindows([overlay, dock, window(pid: appPID)]) == "Point (50, 60) is under Dock's window")
}

@Test func ignoresWindowsThatDoNotContainThePoint() {
    let elsewhere = window(pid: 300, layer: 20, bounds: Frame(x: 500, y: 500, width: 10, height: 10))

    #expect(checkWindows([elsewhere, window(pid: appPID)]) == nil)
}

@Test func refusesAPointWithinTheEdgeMarginOfItsScreen() {
    let screens = [everything, Frame(x: 1000, y: 0, width: 500, height: 800)]
    func check(_ point: Point) -> String? { refusal { try DragGuard.checkAwayFromScreenEdge(point, screens: screens) } }

    #expect(check(Point(x: 500, y: 400)) == nil)
    #expect(check(Point(x: 8, y: 400)) == nil)
    #expect(check(Point(x: 7, y: 400)) == "Point (7, 400) is too close to the screen edge")
    #expect(check(Point(x: 500, y: 793)) == "Point (500, 793) is too close to the screen edge")
    #expect(check(Point(x: 1003, y: 400)) == "Point (1003, 400) is too close to the screen edge")
    #expect(check(Point(x: 2000, y: 400)) == "Point (2000, 400) is too close to the screen edge")
}

@Test func samplesThePathEveryTwentyPointsIncludingBothEnds() {
    let samples = DragGuard.pathSamples(from: Point(x: 0, y: 0), to: Point(x: 100, y: 0))

    #expect(samples.map(\.x) == [0, 20, 40, 60, 80, 100])
    #expect(samples.allSatisfy { $0.y == 0 })
    #expect(DragGuard.pathSamples(from: point, to: point) == [point, point])
}

@Test func refusesADragThatWouldTakeLongerThanTwentySeconds() throws {
    try DragGuard.checkDuration(seconds: 20)

    #expect(
        refusal { try DragGuard.checkDuration(seconds: 29.456) }
            == "Drag too long: 29.5 s; the most is 20 s (distance/100 points per second plus hold)")
}
