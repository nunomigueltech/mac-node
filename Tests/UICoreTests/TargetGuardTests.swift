import Testing

@testable import UICore

private let expected = ExpectedTarget(pid: 100, bundleID: "dev.macnode.fixture", appPath: "/Apps/Fixture.app")
private let goodProcess = ObservedProcess(
    pid: 100, bundleID: "dev.macnode.fixture", executablePath: "/Apps/Fixture.app/Contents/MacOS/Fixture")
private let screenPoint = Point(x: 50, y: 50)
private let coveringBounds = Frame(x: 0, y: 0, width: 200, height: 200)

private func window(owner pid: Int32, name: String, layer: Int = 0) -> WindowInfo {
    WindowInfo(ownerPID: pid, ownerName: name, layer: layer, bounds: coveringBounds)
}

private func refusalMessage(_ body: () throws -> Void) -> String? {
    do {
        try body()
        return nil
    } catch let MacUIError.refused(message) {
        return message
    } catch {
        return "unexpected error \(error)"
    }
}

@Test func acceptsTheExpectedProcess() throws {
    try TargetGuard.checkIdentity(of: goodProcess, expected: expected)
}

@Test func refusesAProcessThatIsNotRunning() {
    let message = refusalMessage { try TargetGuard.checkIdentity(of: nil, expected: expected) }
    #expect(message == "Process 100 is not running")
}

@Test func refusesAProcessWithAnotherPid() {
    let other = ObservedProcess(pid: 101, bundleID: goodProcess.bundleID, executablePath: goodProcess.executablePath)
    #expect(refusalMessage { try TargetGuard.checkIdentity(of: other, expected: expected) } != nil)
}

@Test func refusesABundleIDMismatch() {
    let other = ObservedProcess(pid: 100, bundleID: "com.example.wrong", executablePath: goodProcess.executablePath)
    let message = refusalMessage { try TargetGuard.checkIdentity(of: other, expected: expected) }
    #expect(message?.contains("com.example.wrong") == true)
}

@Test func refusesAMissingBundleID() {
    let other = ObservedProcess(pid: 100, bundleID: nil, executablePath: goodProcess.executablePath)
    #expect(refusalMessage { try TargetGuard.checkIdentity(of: other, expected: expected) } != nil)
}

@Test func refusesAnExecutableOutsideTheAppPath() {
    for path in ["/usr/bin/other", "/Apps/Fixture.app.evil/Contents/MacOS/Fixture", "/Apps/Fixture.app", nil] {
        let other = ObservedProcess(pid: 100, bundleID: goodProcess.bundleID, executablePath: path)
        #expect(refusalMessage { try TargetGuard.checkIdentity(of: other, expected: expected) } != nil, "\(path ?? "nil")")
    }
}

@Test func acceptsAPointOnATargetWindowEvenBelowItsOwnMenu() throws {
    let windows = [window(owner: 100, name: "Fixture", layer: 101), window(owner: 100, name: "Fixture")]
    try TargetGuard.checkPoint(screenPoint, windows: windows, expected: expected)
}

@Test func refusesAPointOnAnotherAppsWindowInFront() {
    let windows = [window(owner: 7, name: "Finder"), window(owner: 100, name: "Fixture")]
    let message = refusalMessage { try TargetGuard.checkPoint(screenPoint, windows: windows, expected: expected) }
    #expect(message?.contains("Finder's window") == true)
}

@Test func refusesAPointOnNoWindow() {
    let windows = [WindowInfo(ownerPID: 100, ownerName: "Fixture", layer: 0, bounds: Frame(x: 500, y: 500, width: 10, height: 10))]
    let message = refusalMessage { try TargetGuard.checkPoint(screenPoint, windows: windows, expected: expected) }
    #expect(message == "Point (50, 50) is not on a window of Fixture")
}

@Test func leavesAnotherAppsOverlayWindowToTheElementHitTest() throws {
    let windows = [
        window(owner: 7, name: "Notification Center", layer: 23), window(owner: 8, name: "Dock", layer: 20),
        window(owner: 100, name: "Fixture"),
    ]
    try TargetGuard.checkPoint(screenPoint, windows: windows, expected: expected)
}

@Test func refusesAPointOnAnotherAppsWindowEvenWithTargetOverlayAbove() {
    let windows = [window(owner: 100, name: "Fixture", layer: 101), window(owner: 7, name: "Finder")]
    let message = refusalMessage { try TargetGuard.checkPoint(screenPoint, windows: windows, expected: expected) }
    #expect(message?.contains("Finder's window") == true)
}

private func hitRefusal(_ hit: ElementHit) -> String? {
    refusalMessage {
        try TargetGuard.checkHitElement(hit, at: screenPoint, expected: expected) { pid in "App\(pid)" }
    }
}

@Test func acceptsAHitOnAnElementOfTheTarget() {
    #expect(hitRefusal(.element(pid: 100)) == nil)
}

@Test func refusesAHitOnAnElementOfAnotherProcessNamingItsOwner() {
    #expect(hitRefusal(.element(pid: 7)) == "Point (50, 50) lands on App7's element, not on Fixture")
}

@Test func refusesAnAccessibilityErrorAtThePointWithItsCode() {
    #expect(hitRefusal(.failed(errorCode: -25205)) == "Cannot tell what is at point (50, 50): accessibility error -25205")
}

@Test func acceptsAnElementOfTheTarget() throws {
    try TargetGuard.checkElementOwnership(elementPID: 100, expected: expected)
}

@Test func refusesAnElementOfAnotherProcess() {
    #expect(refusalMessage { try TargetGuard.checkElementOwnership(elementPID: 5, expected: expected) } != nil)
}

private let popoverBounds = Frame(x: 150, y: 150, width: 100, height: 100)
private let popoverPoint = Point(x: 200, y: 200)
private let targetMainWindow = WindowInfo(windowID: 1, ownerPID: 100, ownerName: "Fixture", layer: 0, bounds: coveringBounds)
private let popoverOfTarget = WindowInfo(
    windowID: 2, ownerPID: 100, ownerName: "Fixture", layer: 101, bounds: popoverBounds)

@Test func acceptsAPointOnAPopoverOfTheTargetThatSticksOutOfItsWindowAboveAnotherApp() throws {
    let finder = WindowInfo(
        windowID: 3, ownerPID: 7, ownerName: "Finder", layer: 0, bounds: Frame(x: 0, y: 0, width: 400, height: 400))
    let sticking = WindowInfo(
        windowID: 2, ownerPID: 100, ownerName: "Fixture", layer: 101, bounds: Frame(x: 150, y: 150, width: 100, height: 100))
    try TargetGuard.checkPoint(
        Point(x: 240, y: 240), windows: [sticking, finder, targetMainWindow], expected: expected)
}

@Test func refusesAPointWhereAnotherAppsWindowIsInFrontOfAPopoverOfTheTarget() {
    let finder = WindowInfo(windowID: 3, ownerPID: 7, ownerName: "Finder", layer: 0, bounds: popoverBounds)
    let message = refusalMessage {
        try TargetGuard.checkPoint(popoverPoint, windows: [finder, popoverOfTarget, targetMainWindow], expected: expected)
    }
    #expect(message?.contains("Finder's window") == true)
}

@Test func refusesAPointOnAWindowOfTheTargetThatIsNotNormalAndMeetsNoWindowOfTheTarget() {
    let faraway = WindowInfo(
        windowID: 2, ownerPID: 100, ownerName: "Fixture", layer: 101, bounds: Frame(x: 500, y: 500, width: 50, height: 50))
    let finder = WindowInfo(
        windowID: 3, ownerPID: 7, ownerName: "Finder", layer: 0, bounds: Frame(x: 400, y: 400, width: 400, height: 400))
    let message = refusalMessage {
        try TargetGuard.checkPoint(Point(x: 510, y: 510), windows: [faraway, finder, targetMainWindow], expected: expected)
    }
    #expect(message?.contains("Finder's window") == true)
}

@Test func labelsAnElementByDescriptionThenTitle() {
    #expect(AccessibilityNode.label(role: "AXButton", description: "D", title: "T", value: "V") == "D")
    #expect(AccessibilityNode.label(role: "AXButton", description: nil, title: "T", value: "V") == "T")
}

@Test func labelsStaticTextByItsValueWhenItHasNoDescriptionOrTitle() {
    #expect(AccessibilityNode.label(role: "AXStaticText", description: nil, title: nil, value: "Count: 1") == "Count: 1")
}

@Test func doesNotLabelOtherRolesByTheirValue() {
    #expect(AccessibilityNode.label(role: "AXTextField", description: nil, title: nil, value: "typed") == nil)
}

@Test func exitCodeOfARefusalIs77() {
    #expect(MacUIError.refused("x").exitCode == 77)
}
