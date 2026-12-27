import UICore

// What a live session's clicks ask of an element before they act. Kept out of UICore, which `macui` links:
// a change there voids `macui`'s privacy grants.

extension AccessibilityNode {
    /// Roles whose disabled state AppKit and SwiftUI report truthfully. Windows, groups and text areas can
    /// read as disabled although they work.
    private static let rolesRefusedWhenDisabled: Set<String> = [
        "AXButton", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton",
    ]

    public var isDisabledControl: Bool { !enabled && Self.rolesRefusedWhenDisabled.contains(role) }

    /// The share of its group's width that a real segmented control's segments exceed.
    private static let filledShare = 0.75

    /// True for a segmented group whose segments do not fill it. SwiftUI's `accessibilityRepresentation` gives
    /// such segments: the group's frame is where the control is drawn, the segments' frames are not.
    public var hasStandInSegments: Bool {
        guard role == "AXTabGroup" || role == "AXRadioGroup", let first = children.first,
            children.allSatisfy({ $0.role == "AXRadioButton" && $0.frame.y == first.frame.y })
        else { return false }
        let left = children.map(\.frame.x).min() ?? 0
        let right = children.map { $0.frame.x + $0.frame.width }.max() ?? 0
        return right - left < frame.width * Self.filledShare
    }
}

extension Frame {
    /// JSON has no infinity, so the frame of an element that reports no real place, as a null rectangle does,
    /// reads as empty.
    public var zeroedIfNotFinite: Frame {
        [x, y, width, height].allSatisfy(\.isFinite) ? self : Frame(x: 0, y: 0, width: 0, height: 0)
    }

    /// Where the segment at `index` of `count` equal ones is drawn inside this frame of their group.
    public func equalShare(at index: Int, of count: Int) -> Frame {
        let share = width / Double(count)
        return Frame(x: x + share * Double(index), y: y, width: share, height: height)
    }

    /// `point`, moved out to each edge that it is at most `distance` inside of.
    public func pullingToEdges(_ point: Point, within distance: Double) -> Point {
        func pull(_ value: Double, from start: Double, to end: Double) -> Double {
            if value >= end - distance { return end }
            return value <= start + distance ? start : value
        }
        return Point(x: pull(point.x, from: x, to: x + width), y: pull(point.y, from: y, to: y + height))
    }
}
