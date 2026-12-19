import Testing

@testable import UICore

private let expected = ExpectedTarget(pid: 100, bundleID: "dev.macnode.fixture", appPath: "/Apps/Fixture.app")
private let screen = Frame(x: 0, y: 0, width: 1000, height: 800)
private let documentBounds = Frame(x: 100, y: 100, width: 600, height: 500)

private func window(_ id: UInt32, _ bounds: Frame, layer: Int = 0, owner: Int32 = 100) -> WindowInfo {
    WindowInfo(windowID: id, ownerPID: owner, ownerName: "App\(owner)", layer: layer, bounds: bounds)
}

private func area(_ windows: [WindowInfo], screens: [Frame] = [screen]) throws -> CaptureArea {
    try CaptureArea.require(of: expected, in: windows, screens: screens)
}

@Test func coversTheMainWindowAloneWhenTheAppHasOneWindow() throws {
    let captureArea = try area([window(1, documentBounds)])
    #expect(captureArea.bounds == documentBounds)
    #expect(captureArea.mainWindow.windowID == 1)
    #expect(captureArea.screen == screen)
}

@Test func includesAPopoverInsideTheMainWindowAndKeepsTheParentMain() throws {
    let popover = window(2, Frame(x: 200, y: 150, width: 350, height: 374))
    let captureArea = try area([popover, window(1, documentBounds)])
    #expect(captureArea.bounds == documentBounds)
    #expect(captureArea.mainWindow.windowID == 1)
    #expect(captureArea.windows.map(\.windowID) == [1, 2])
}

@Test func growsTheAreaToAPopoverThatSticksOutOfTheMainWindow() throws {
    let popover = window(2, Frame(x: 600, y: 300, width: 300, height: 200))
    let captureArea = try area([popover, window(1, documentBounds)])
    #expect(captureArea.bounds == Frame(x: 100, y: 100, width: 800, height: 500))
    #expect(captureArea.mainWindow.windowID == 1)
}

@Test func measuresPixelsFromTheOriginOfTheUnionArea() throws {
    let popover = window(2, Frame(x: 50, y: 150, width: 100, height: 100))
    let captureArea = try area([popover, window(1, documentBounds)])
    let geometry = ScreenshotGeometry(pointSize: Size(width: captureArea.bounds.width, height: captureArea.bounds.height))
    let origin = Point(x: captureArea.bounds.x, y: captureArea.bounds.y)
    #expect(geometry.pixelFrame(of: popover.bounds, origin: origin) == Frame(x: 0, y: 50, width: 100, height: 100))
}

@Test func clampsTheAreaToTheScreenHoldingTheMainWindow() throws {
    let popover = window(2, Frame(x: 600, y: 300, width: 600, height: 200))
    #expect(try area([popover, window(1, documentBounds)]).bounds == Frame(x: 100, y: 100, width: 900, height: 500))
}

@Test func leavesOutAWindowOfTheAppThatDoesNotMeetTheMainWindow() throws {
    let faraway = window(2, Frame(x: 800, y: 700, width: 150, height: 100))
    let captureArea = try area([window(1, documentBounds), faraway])
    #expect(captureArea.bounds == documentBounds)
    #expect(captureArea.windows.map(\.windowID) == [1])
}

@Test func leavesOutAWindowOfAnotherAppThatMeetsTheMainWindow() throws {
    let finder = window(2, Frame(x: 600, y: 300, width: 300, height: 200), owner: 7)
    #expect(try area([finder, window(1, documentBounds)]).bounds == documentBounds)
}

@Test func leavesOutAWindowAboveTheNormalLayerEvenWhenItMeetsTheMainWindow() throws {
    let tooltip = window(2, Frame(x: 600, y: 300, width: 300, height: 200), layer: 3)
    let captureArea = try area([tooltip, window(1, documentBounds)])
    #expect(captureArea.windows.map(\.windowID) == [1])
    #expect(captureArea.bounds == documentBounds)
}

@Test func takesASeparateWindowInFrontAsMainWhenItDoesNotTouchTheDocument() throws {
    let settings = window(2, Frame(x: 750, y: 150, width: 200, height: 150))
    let captureArea = try area([settings, window(1, documentBounds)])
    #expect(captureArea.mainWindow.windowID == 2)
    #expect(captureArea.bounds == settings.bounds)
}

@Test func treatsAWindowWithinTheTouchMarginOfALargerWindowBehindItAsPartOfIt() throws {
    let nearby = window(2, Frame(x: 701, y: 150, width: 100, height: 100))
    #expect(try area([nearby, window(1, documentBounds)]).mainWindow.windowID == 1)
}

@Test func takesTheFrontDocumentWhenOverlappingDocumentsAreAsLarge() throws {
    let front = window(2, Frame(x: 200, y: 150, width: 600, height: 500))
    #expect(try area([front, window(1, documentBounds)]).mainWindow.windowID == 2)
}

@Test func takesTheLargerWindowBehindAsMainWhenASmallerOneInFrontOverlapsIt() throws {
    let smaller = window(2, Frame(x: 150, y: 150, width: 200, height: 200))
    #expect(try area([smaller, window(1, documentBounds)]).mainWindow.windowID == 1)
}

@Test func recordsNoScreenWhenNoneOverlapsTheMainWindow() throws {
    let elsewhere = Frame(x: 3000, y: 0, width: 1000, height: 800)
    let captureArea = try area([window(1, documentBounds)], screens: [elsewhere])
    #expect(captureArea.screen == nil)
    #expect(captureArea.bounds == documentBounds)
}

@Test func refusesWithoutANormalWindowOfTheApp() {
    let popoverLayer = window(2, documentBounds, layer: 101)
    #expect(throws: MacUIError.refused("Fixture has no window on screen")) {
        try area([popoverLayer, window(1, documentBounds, owner: 7)])
    }
}
