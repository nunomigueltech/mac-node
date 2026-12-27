import UICore

/// Where the window server puts a window that it drags, in AppKit's coordinates, whose y grows upwards.
public enum WindowMove {
    /// The window keeps its place under the pointer, but its title bar does not pass under the menu bar:
    /// `highestTop` is the top of the screen's visible part.
    public static func origin(
        from originAtStart: Point, pointerFrom pointerAtStart: Point, to pointer: Point, windowHeight: Double,
        highestTop: Double
    ) -> Point {
        Point(
            x: originAtStart.x + pointer.x - pointerAtStart.x,
            y: min(originAtStart.y + pointer.y - pointerAtStart.y, highestTop - windowHeight))
    }
}
