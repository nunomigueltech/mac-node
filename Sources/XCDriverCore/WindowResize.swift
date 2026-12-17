import UICore

/// What counts as a window that has the requested size. The drag that resizes a window lands a few points off, and
/// the screen edge or the app's size limits can stop it short.
public enum WindowResize {
    public static let toleranceInPoints = 10.0

    /// The slowest drag velocity that still resizes a window.
    public static let slowestDragPointsPerSecond = 100.0

    /// Longest time one drag may take. The driver answers within `mac-run`'s 60 s reply timeout, so the drags of
    /// one `resize` (at most three, plus the hold before each) must stay well under it.
    public static let longestDragSeconds = 10.0

    public static func isReached(_ reached: Size, requested: Size) -> Bool {
        abs(reached.width - requested.width) <= toleranceInPoints
            && abs(reached.height - requested.height) <= toleranceInPoints
    }

    /// Where the drag from the window's bottom right corner ends: the point that would give the requested size,
    /// held inside the screen so that a size beyond the screen never aims the drag past its edge.
    public static func dragEnd(corner: Point, window: Size, requested: Size, screen: Frame) -> Point {
        let wanted = Point(x: corner.x + requested.width - window.width, y: corner.y + requested.height - window.height)
        return Point(
            x: min(max(wanted.x, screen.x), screen.x + screen.width - 1),
            y: min(max(wanted.y, screen.y), screen.y + screen.height - 1))
    }

    /// The slowest velocity that covers `distance` within `longestDragSeconds`, never below the velocity that
    /// still resizes.
    public static func dragVelocityInPointsPerSecond(distance: Double) -> Double {
        max(slowestDragPointsPerSecond, distance / longestDragSeconds)
    }

    /// Whether a drag changed the width or the height by more than the tolerance. A drag that did not will not
    /// do better when repeated.
    public static func madeProgress(from before: Size, to after: Size) -> Bool {
        abs(after.width - before.width) > toleranceInPoints || abs(after.height - before.height) > toleranceInPoints
    }

    public static func checkReached(_ reached: Size, requested: Size) throws {
        guard isReached(reached, requested: requested) else {
            throw MacUIError.invalidInput(
                "The window reached \(describe(reached)), not the requested \(describe(requested)); "
                    + "the screen edge or the app's size limits stop it")
        }
    }

    private static func describe(_ size: Size) -> String {
        "\(Int(size.width.rounded()))x\(Int(size.height.rounded()))"
    }
}
