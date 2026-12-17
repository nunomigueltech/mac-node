import Testing
import UICore

@testable import XCDriverCore

// Recorded on the Mac with a "Login Items, App Background Activity" banner on screen: the CGWindowList windows of
// Notification Center and the elements of its accessibility snapshot, grouped by top-level window.
private let fullScreen = Frame(x: 0, y: 0, width: 1920, height: 1080)
private let bannerFrame = Frame(x: 1560, y: 42, width: 344, height: 90)
private let widgetLayer = -2_147_483_601

private func notificationCenterWindow(_ bounds: Frame, layer: Int) -> WindowInfo {
    WindowInfo(ownerPID: 527, ownerName: "Notification Center", layer: layer, bounds: bounds)
}

private func element(_ label: String, _ x: Double, _ y: Double, _ width: Double, _ height: Double)
    -> NotificationElement
{
    NotificationElement(label: label, frame: Frame(x: x, y: y, width: width, height: height))
}

private func widgetWindow(x: Double, y: Double, width: Double, height: Double, label: String) -> NotificationWindowSnapshot {
    NotificationWindowSnapshot(
        frame: Frame(x: x, y: y, width: width, height: height),
        elements: [
            element("", x, y, width, height),
            element("", x, y, width, height),
            element(label, x + 8, y + 8, width - 16, height - 16),
        ])
}

private let recordedWindows = [
    notificationCenterWindow(fullScreen, layer: 23),
    notificationCenterWindow(Frame(x: 8, y: 218, width: 360, height: 180), layer: widgetLayer),
    notificationCenterWindow(Frame(x: 188, y: 38, width: 180, height: 180), layer: widgetLayer),
    notificationCenterWindow(Frame(x: 8, y: 38, width: 180, height: 180), layer: widgetLayer),
]

private let bannerWindowSnapshot = NotificationWindowSnapshot(
    frame: fullScreen,
    elements: [
        element("", 0, 0, 1920, 1080),
        element("", 0, 0, 1920, 1080),
        element("", 1168, 0, 752, 971),
        element("", 1168, 0, 752, 971),
        element("Login Items, App Background Activity, …", 1560, 42, 344, 90),
        element("", 1569.5, 67.5, 39, 39),
        element("", 1618, 54, 156.5, 16),
        element("", 1618, 71, 265, 48),
    ])

private let recordedSnapshot = [
    bannerWindowSnapshot,
    widgetWindow(x: 8, y: 218, width: 360, height: 180, label: "Photos"),
    widgetWindow(x: 188, y: 38, width: 180, height: 180, label: "Weather"),
    widgetWindow(x: 8, y: 38, width: 180, height: 180, label: "Calendar"),
    NotificationWindowSnapshot(
        frame: Frame(x: 0, y: 0, width: 1920, height: 30),
        elements: [element("", 0, 0, 1920, 30)]),
]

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

@Test func findsOnlyTheBannerInTheRecordedSnapshot() {
    let frames = NotificationOverlay.bannerFrames(in: recordedSnapshot, windows: recordedWindows)
    #expect(frames == [bannerFrame])
}

@Test func ignoresWidgetsInWindowsAtNegativeLayers() {
    let widgetsOnly = Array(recordedSnapshot.dropFirst())
    #expect(NotificationOverlay.bannerFrames(in: widgetsOnly, windows: recordedWindows).isEmpty)
}

@Test func findsNoBannerWhenTheOverlayWindowIsNotAboveLayerZero() {
    let windows = [notificationCenterWindow(fullScreen, layer: 0)] + recordedWindows.dropFirst()
    #expect(NotificationOverlay.bannerFrames(in: recordedSnapshot, windows: windows).isEmpty)
}

@Test func matchesSnapshotWindowsToWindowsWithinOnePoint() {
    let windows = [notificationCenterWindow(Frame(x: 0, y: 0, width: 1920, height: 1079.5), layer: 23)]
    #expect(NotificationOverlay.bannerFrames(in: [bannerWindowSnapshot], windows: windows) == [bannerFrame])
}

@Test func findsNoBannerWithoutNotificationCenterWindows() {
    #expect(NotificationOverlay.bannerFrames(in: recordedSnapshot, windows: []).isEmpty)
}

@Test func refusesAPointUnderTheBanner() {
    let message = refusalMessage {
        try NotificationOverlay.checkPoint(Point(x: 1700, y: 80), bannerFrames: [bannerFrame])
    }
    #expect(message == "Point (1700, 80) is under a notification banner")
}

@Test func acceptsPointsOutsideTheBanner() throws {
    let outside = [Point(x: 1559, y: 80), Point(x: 1700, y: 132), Point(x: 100, y: 100), Point(x: 1800, y: 500)]
    for point in outside {
        try NotificationOverlay.checkPoint(point, bannerFrames: [bannerFrame])
    }
}

@Test func acceptsEveryPointWhenNoBannerIsShown() throws {
    try NotificationOverlay.checkPoint(Point(x: 1700, y: 80), bannerFrames: [])
}
