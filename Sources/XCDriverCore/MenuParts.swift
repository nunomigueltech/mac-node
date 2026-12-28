/// The private parts of AppKit that the real menus of a hidden copy need, by the names under which a missing one is
/// reported. The harness uses them, and `mac-run` reports no other name from a copy's log, which the app writes to
/// as well.
public enum MenuParts {
    /// The methods of the tracking sessions that are made inert: they would start an event loop or event monitors,
    /// or take the key focus.
    public static let trackingMethods = [
        "NSMenuTrackingSession": [
            "startRunningMenuEventLoop:", "startMonitoringEvents:", "startGestureRecognizersAndEventMonitors:",
            "_setupMenuTracking", "sendBeginTrackingNotifications", "sendEndTrackingNotifications",
            "_startGestureRecognizers:",
        ],
        "NSContextMenuTrackingSession": ["startMonitoringEvents:"],
        "NSMenuBarTrackingSession": [
            "_setupMenuTracking", "sendBeginTrackingNotifications", "sendEndTrackingNotifications",
        ],
    ]
    public static let windowClass = "NSPopupMenuWindow"
    public static let orderWindow = "_reallyDoOrderWindow:"
    public static let relativeToRect = "_popUpMenuRelativeToRect:inView:width:flags:selectedItemIndexProvider:"
    public static let implementation = "associatedImpl"
    public static let highlightItem = "highlightItemAtIndex:"
    public static let openSubmenu = "openSubmenuFromHighlightedItem"
    public static let unhighlightItem = "unhighlightItemIfNeeded"

    public static let names =
        trackingMethods.flatMap { name, selectors in selectors.map { "\(name).\($0)" } }.sorted() + [
            "NSWindow.\(orderWindow)", relativeToRect, implementation, highlightItem, openSubmenu, unhighlightItem,
        ]
}
