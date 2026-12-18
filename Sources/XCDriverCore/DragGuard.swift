import Foundation
import UICore

/// A window of the system's window list with its opacity, which `WindowInfo` leaves out.
public struct ScreenWindow: Equatable, Sendable {
    public let ownerPID: Int32
    public let ownerName: String
    public let layer: Int
    public let alpha: Double
    public let bounds: Frame

    public init(ownerPID: Int32, ownerName: String, layer: Int, alpha: Double, bounds: Frame) {
        self.ownerPID = ownerPID
        self.ownerName = ownerName
        self.layer = layer
        self.alpha = alpha
        self.bounds = bounds
    }
}

/// What a drag may start on, pass over and end on. The click checks (`TargetGuard`) only look at normal windows, so a
/// drop could still land on the Dock, the menu bar or another app's floating panel; these checks close that gap.
public enum DragGuard {
    /// An auto-hidden Dock and a full-screen menu bar appear when the pointer reaches the screen edge.
    public static let screenEdgeMarginInPoints = 8.0
    public static let pathSampleSpacingInPoints = 20.0
    public static let longestDragSeconds = 20.0

    /// The owner name of macOS's Automation Mode overlay, which covers the desktop while XCUITest drives it.
    public static let automationOverlayOwnerName = "AutomationModeUI"

    /// Refuses a point under a visible window of another app. `windows` are front to back. A window of the app ends the
    /// search, because whatever lies behind it is not under the pointer. Two kinds of windows are skipped: Notification
    /// Center's, which always has a full-screen one (its banners have their own check), and the Automation Mode overlay
    /// (`automationOverlayOwnerName`), which is on screen all through an XCUITest session and takes no clicks.
    public static func checkNoOtherWindow(
        at point: Point, windows: [ScreenWindow], appPID: Int32, notificationCenterPID: Int32?
    ) throws {
        let windowsUnderPoint = windows.filter { $0.layer >= 0 && $0.alpha > 0 && $0.bounds.contains(point) }
        let windowsThatCount = windowsUnderPoint.filter {
            $0.ownerPID != notificationCenterPID && $0.ownerName != automationOverlayOwnerName
        }
        for window in windowsThatCount {
            if window.ownerPID == appPID { return }
            throw MacUIError.refused("Point \(describe(point)) is under \(window.ownerName)'s window")
        }
    }

    /// Refuses a point near an edge of the screen that holds it, or on no screen.
    public static func checkAwayFromScreenEdge(_ point: Point, screens: [Frame]) throws {
        let margin = screenEdgeMarginInPoints
        guard let screen = screens.first(where: { $0.contains(point) }),
            point.x - screen.x >= margin, screen.x + screen.width - point.x > margin,
            point.y - screen.y >= margin, screen.y + screen.height - point.y > margin
        else {
            throw MacUIError.refused("Point \(describe(point)) is too close to the screen edge")
        }
    }

    /// The points of the straight path from `start` to `end`, a sample every `pathSampleSpacingInPoints`, both ends included.
    public static func pathSamples(from start: Point, to end: Point) -> [Point] {
        let distance = hypot(end.x - start.x, end.y - start.y)
        let stepCount = max(1, Int((distance / pathSampleSpacingInPoints).rounded(.up)))
        return (0...stepCount).map { step in
            let fraction = Double(step) / Double(stepCount)
            return Point(x: start.x + (end.x - start.x) * fraction, y: start.y + (end.y - start.y) * fraction)
        }
    }

    /// Refuses a drag that would take longer than `longestDragSeconds`, with the time it would take.
    public static func checkDuration(seconds: Double) throws {
        guard seconds > longestDragSeconds else { return }
        throw MacUIError.invalidInput(
            "Drag too long: \(String(format: "%.1f", seconds)) s; the most is \(Int(longestDragSeconds)) s "
                + "(distance/100 points per second plus hold)")
    }

    private static func describe(_ point: Point) -> String {
        "(\(Int(point.x.rounded())), \(Int(point.y.rounded())))"
    }
}
