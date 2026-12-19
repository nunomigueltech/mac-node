import Foundation

/// What a macOS screenshot covers: the app's main window plus the app's other normal on-screen windows that meet
/// it (a popover or a sheet), cut to the screen. Clicks, the tree's frames and the point checks all measure from
/// this area's origin, so a pixel of the screenshot and a point of a click agree.
public struct CaptureArea: Equatable, Sendable {
    /// Windows that lie within this distance of a larger window of the app belong to it, not to the main window.
    static let touchMarginInPoints = 2.0

    public let mainWindow: WindowInfo
    /// The main window first, then the other windows of the app that meet it.
    public let windows: [WindowInfo]
    /// The union of the windows, clamped to `screen`.
    public let bounds: Frame
    /// The screen that holds most of the main window; nil when no screen overlaps it.
    public let screen: Frame?

    /// The area of the target, refusing when it has no normal window on screen. `windows` is front to back, as the
    /// window list gives them, and `screens` are in the same top left coordinates.
    public static func require(of expected: ExpectedTarget, in windows: [WindowInfo], screens: [Frame]) throws -> CaptureArea {
        let areaWindows = Self.windows(of: expected, in: windows)
        guard let mainWindow = areaWindows.first else {
            throw MacUIError.refused("\(expected.displayName) has no window on screen")
        }
        let union = areaWindows.dropFirst().reduce(mainWindow.bounds) { $0.union($1.bounds) }
        func overlapWithMainWindow(_ screen: Frame) -> Double { screen.intersection(mainWindow.bounds)?.area ?? 0 }
        let screen = screens.max { overlapWithMainWindow($0) < overlapWithMainWindow($1) }
            .flatMap { overlapWithMainWindow($0) > 0 ? $0 : nil }
        return CaptureArea(
            mainWindow: mainWindow, windows: areaWindows, bounds: screen.flatMap(union.intersection) ?? union,
            screen: screen)
    }

    /// The main window of the target first, then its other normal windows that meet it; empty without a normal window.
    /// The main window is the first, front to back, that does not touch a larger window of the app behind it, so a
    /// popover over its window is not main, and a separate window in front is.
    static func windows(of expected: ExpectedTarget, in windows: [WindowInfo]) -> [WindowInfo] {
        let normalWindows = windows.filter { $0.ownerPID == expected.pid && $0.layer == TargetGuard.normalWindowLayer }
        let mainIndex = normalWindows.indices.first { index in
            let window = normalWindows[index]
            return !normalWindows[(index + 1)...].contains {
                $0.bounds.area > window.bounds.area
                    && window.bounds.expanded(by: touchMarginInPoints).intersection($0.bounds) != nil
            }
        }
        guard let mainIndex else { return [] }
        let mainWindow = normalWindows[mainIndex]
        let meetingWindows = normalWindows.enumerated().filter {
            $0.offset != mainIndex && $0.element.bounds.intersection(mainWindow.bounds) != nil
        }
        return [mainWindow] + meetingWindows.map(\.element)
    }
}
