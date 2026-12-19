import Foundation

/// What a macOS screenshot covers: the app's main window plus every other on-screen window of the app that
/// meets it (a popover or a sheet), cut to the screen. Clicks, the tree's frames and the point checks all
/// measure from this area's origin, so a pixel of the screenshot and a point of a click agree.
public struct CaptureArea: Equatable, Sendable {
    /// The app's largest normal on-screen window, the one `window_resize` acts on.
    public let mainWindow: WindowInfo
    /// The main window first, then the other windows of the app that meet it.
    public let windows: [WindowInfo]
    /// The union of the windows, clamped to the screen that holds most of the main window.
    public let bounds: Frame

    /// The area of the target, or nil when it has no normal window on screen. `windows` is front to back, as
    /// the window list gives them, and `screens` are in the same top left coordinates.
    public static func find(of expected: ExpectedTarget, in windows: [WindowInfo], screens: [Frame]) -> CaptureArea? {
        let targetWindows = windows.filter { $0.ownerPID == expected.pid }
        let normalWindows = targetWindows.filter { $0.layer == TargetGuard.normalWindowLayer }
        guard let mainWindow = normalWindows.reduce(nil as WindowInfo?, { largest, candidate in
            guard let largest else { return candidate }
            return candidate.bounds.area > largest.bounds.area ? candidate : largest
        }) else { return nil }

        let meetingWindows = targetWindows.filter {
            $0 != mainWindow && $0.bounds.intersection(mainWindow.bounds) != nil
        }
        let areaWindows = [mainWindow] + meetingWindows
        let union = areaWindows.dropFirst().reduce(mainWindow.bounds) { $0.union($1.bounds) }
        return CaptureArea(
            mainWindow: mainWindow, windows: areaWindows, bounds: clamped(union, toScreenHolding: mainWindow.bounds, in: screens))
    }

    private static func clamped(_ area: Frame, toScreenHolding mainWindow: Frame, in screens: [Frame]) -> Frame {
        func overlap(_ screen: Frame) -> Double { screen.intersection(mainWindow)?.area ?? 0 }
        guard let screen = screens.max(by: { overlap($0) < overlap($1) }) else { return area }
        return area.intersection(screen) ?? area
    }
}
