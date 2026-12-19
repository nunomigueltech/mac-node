import AppKit
import CoreGraphics
import Foundation
import UICore

enum WindowListing {
    /// On-screen windows of all apps, front to back. Needs no permission.
    static func currentWindows() -> [WindowInfo] {
        let options: CGWindowListOption = [.optionOnScreenOnly]
        guard let entries = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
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
                layer: layer,
                bounds: Frame(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height))
        }
    }

    /// The screens in the top left coordinates of window frames, whose origin is the top left of the main screen.
    static func screenFrames() -> [Frame] {
        guard let mainScreenHeight = NSScreen.screens.first?.frame.height else { return [] }
        return NSScreen.screens.map {
            Frame(x: $0.frame.minX, y: mainScreenHeight - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height)
        }
    }
}
