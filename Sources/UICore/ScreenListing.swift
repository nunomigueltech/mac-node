import CoreGraphics
import Foundation

/// What the window server says is on screen, in the top left coordinates of window frames, whose origin is the top
/// left of the main display. Needs no permission.
public enum ScreenListing {
    /// The on-screen windows of all apps, front to back.
    public static func onScreenWindows() -> [WindowInfo] {
        let options: CGWindowListOption = [.optionOnScreenOnly]
        let entries = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        return entries.compactMap { entry in
            guard let windowID = entry[kCGWindowNumber as String] as? UInt32,
                let ownerPID = entry[kCGWindowOwnerPID as String] as? Int32,
                let layer = entry[kCGWindowLayer as String] as? Int,
                let boundsEntry = entry[kCGWindowBounds as String] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: boundsEntry)
            else { return nil }
            return WindowInfo(
                windowID: windowID, ownerPID: ownerPID,
                ownerName: entry[kCGWindowOwnerName as String] as? String ?? "process \(ownerPID)",
                layer: layer, alpha: entry[kCGWindowAlpha as String] as? Double ?? 1, bounds: Frame(bounds))
        }
    }

    /// The frames of all active displays.
    public static func screenFrames() -> [Frame] {
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        CGGetActiveDisplayList(displayCount, &displays, &displayCount)
        return displays.prefix(Int(displayCount)).map { Frame(CGDisplayBounds($0)) }
    }

    /// The display with the menu bar.
    public static func mainScreenFrame() -> Frame {
        Frame(CGDisplayBounds(CGMainDisplayID()))
    }
}

extension Frame {
    public init(_ rect: CGRect) {
        self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
    }
}
