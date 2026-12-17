import UICore

/// One element of the Notification Center accessibility snapshot, as plain values.
public struct NotificationElement: Equatable, Sendable {
    public var label: String
    public var frame: Frame

    public init(label: String, frame: Frame) {
        self.label = label
        self.frame = frame
    }
}

/// A top-level window of the Notification Center snapshot: its frame and all its elements, itself first.
public struct NotificationWindowSnapshot: Equatable, Sendable {
    public var frame: Frame
    public var elements: [NotificationElement]

    public init(frame: Frame, elements: [NotificationElement]) {
        self.frame = frame
        self.elements = elements
    }
}

/// Finds the notification banners on screen. Banners are not windows of their own: Notification Center draws
/// them inside one full-display window at a positive layer, so their frames come from its accessibility snapshot.
public enum NotificationOverlay {
    /// A snapshot window and a CGWindowList window are the same window when their frames agree to this many points.
    private static let frameMatchTolerance = 1.0

    /// The frames of the elements that have a label, inside snapshot windows that are Notification Center windows
    /// at a layer above 0. Widgets sit in windows at negative layers and the full-screen and container elements
    /// have no label, so neither counts.
    public static func bannerFrames(
        in snapshotWindows: [NotificationWindowSnapshot], windows: [WindowInfo]
    ) -> [Frame] {
        let overlayWindowFrames = windows.filter { $0.layer > 0 }.map(\.bounds)
        return snapshotWindows
            .filter { snapshotWindow in
                overlayWindowFrames.contains { isSameFrame($0, snapshotWindow.frame) }
            }
            .flatMap(\.elements)
            .filter { !$0.label.isEmpty }
            .map(\.frame)
    }

    public static func checkPoint(_ screenPoint: Point, bannerFrames: [Frame]) throws {
        guard bannerFrames.contains(where: { $0.contains(screenPoint) }) else { return }
        let x = Int(screenPoint.x.rounded())
        let y = Int(screenPoint.y.rounded())
        throw MacUIError.refused("Point (\(x), \(y)) is under a notification banner")
    }

    private static func isSameFrame(_ first: Frame, _ second: Frame) -> Bool {
        abs(first.x - second.x) <= frameMatchTolerance && abs(first.y - second.y) <= frameMatchTolerance
            && abs(first.width - second.width) <= frameMatchTolerance
            && abs(first.height - second.height) <= frameMatchTolerance
    }
}
