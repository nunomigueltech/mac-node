import Testing

@testable import UICore

private let expected = ExpectedTarget(pid: 100, bundleID: "dev.macnode.fixture", appPath: "/Apps/Fixture.app")
private let screen = Frame(x: 0, y: 0, width: 1000, height: 800)
private let mainBounds = Frame(x: 100, y: 100, width: 600, height: 500)

private func window(_ id: UInt32, _ bounds: Frame, layer: Int = 0, owner: Int32 = 100) -> WindowInfo {
    WindowInfo(windowID: id, ownerPID: owner, ownerName: "App\(owner)", layer: layer, bounds: bounds)
}

private func findArea(_ windows: [WindowInfo], screens: [Frame] = [screen]) -> CaptureArea? {
    CaptureArea.find(of: expected, in: windows, screens: screens)
}

@Test func coversTheMainWindowAloneWhenTheAppHasOneWindow() throws {
    let area = try #require(findArea([window(1, mainBounds)]))
    #expect(area.bounds == mainBounds)
    #expect(area.mainWindow.windowID == 1)
}

@Test func includesAPopoverInsideTheMainWindowAndKeepsTheMainWindowMain() throws {
    let popover = window(2, Frame(x: 200, y: 150, width: 350, height: 374))
    let area = try #require(findArea([popover, window(1, mainBounds)]))
    #expect(area.bounds == mainBounds)
    #expect(area.mainWindow.windowID == 1)
    #expect(area.windows.map(\.windowID) == [1, 2])
}

@Test func growsTheAreaToAPopoverThatSticksOutOfTheMainWindow() throws {
    let popover = window(2, Frame(x: 600, y: 300, width: 300, height: 200), layer: 101)
    let area = try #require(findArea([popover, window(1, mainBounds)]))
    #expect(area.bounds == Frame(x: 100, y: 100, width: 800, height: 500))
}

@Test func clampsTheAreaToTheScreenHoldingTheMainWindow() throws {
    let popover = window(2, Frame(x: 600, y: 300, width: 600, height: 200))
    let area = try #require(findArea([popover, window(1, mainBounds)]))
    #expect(area.bounds == Frame(x: 100, y: 100, width: 900, height: 500))
}

@Test func leavesOutAWindowOfTheAppThatDoesNotMeetTheMainWindow() throws {
    let faraway = window(2, Frame(x: 800, y: 700, width: 150, height: 100))
    let area = try #require(findArea([faraway, window(1, mainBounds)]))
    #expect(area.bounds == mainBounds)
    #expect(area.windows.map(\.windowID) == [1])
}

@Test func leavesOutAWindowOfAnotherAppThatMeetsTheMainWindow() throws {
    let finder = window(2, Frame(x: 600, y: 300, width: 300, height: 200), owner: 7)
    #expect(findArea([finder, window(1, mainBounds)])?.bounds == mainBounds)
}

@Test func takesTheLargestNormalWindowAsMainEvenWhenASmallerOneIsInFront() throws {
    let smallWindow = window(2, Frame(x: 150, y: 150, width: 200, height: 200))
    let area = try #require(findArea([smallWindow, window(1, mainBounds)]))
    #expect(area.mainWindow.windowID == 1)
}

@Test func hasNoAreaWithoutANormalWindowOfTheApp() {
    let popover = window(2, mainBounds, layer: 101)
    #expect(findArea([popover, window(1, mainBounds, owner: 7)]) == nil)
}

@Test func measuresPixelsFromTheOriginOfTheUnionArea() throws {
    let popover = window(2, Frame(x: 50, y: 150, width: 100, height: 100))
    let area = try #require(findArea([popover, window(1, mainBounds)]))
    let geometry = ScreenshotGeometry(pointSize: Size(width: area.bounds.width, height: area.bounds.height))
    let popoverFrame = geometry.pixelFrame(of: popover.bounds, origin: Point(x: area.bounds.x, y: area.bounds.y))
    #expect(area.bounds.x == 50)
    #expect(popoverFrame == Frame(x: 0, y: 50, width: 100, height: 100))
}
