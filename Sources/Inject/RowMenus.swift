import AppKit

/// The menu of a SwiftUI list row that the list cannot select (`.selectionDisabled()` with `.contextMenu`): the
/// row's hosting view keeps the right mouse down that a copy sends, so the list, which holds the menu, never gets it.
@MainActor
enum RowMenus {
    /// Called once a right-click at `point` of `window` is in the queue. When the click opens no menu and its mouse
    /// down ends in a list row's hosting view, the list is given the mouse down, and its own code answers as it does
    /// for any other row: it finds the clicked row and opens that row's menu, or none.
    static func open(at point: NSPoint, in window: NSWindow) {
        Harness.pump(0.1)
        guard capturedMenu == nil,
            let hit = window.contentView?.superview?.hitTest(point),
            String(describing: Swift.type(of: hit)).hasPrefix("CellHostingView"),
            let list = sequence(first: hit, next: \.superview).lazy.compactMap({ $0 as? NSTableView }).first,
            let down = NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: VirtualMouse.modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1)
        else { return }
        list.rightMouseDown(with: down)
    }
}
