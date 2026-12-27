/// What AppKit decides about full screen, for the copy's imitation of it.
public enum FullScreenRules {
    /// From the window's public settings. A window that is made both primary and none is primary.
    public static func isAllowed(isPrimary: Bool, isRefused: Bool, isResizable: Bool) -> Bool {
        isPrimary || (!isRefused && isResizable)
    }

    /// Whether the content gets the whole window. In full screen the title bar leaves the window; only a toolbar
    /// that stays on screen still covers the top of the content.
    public static func givesContentWholeWindow(hasVisibleToolbar: Bool, isToolbarHiddenByApp: Bool) -> Bool {
        !hasVisibleToolbar || isToolbarHiddenByApp
    }

    /// The actions of "Move & Resize" that only set the frame of their own window. Other tiling items are left out:
    /// they arrange other apps' windows or make a Space.
    public static let tilingActions: Set<String> = ["_zoomLeft:", "_zoomRight:", "_zoomTop:", "_zoomBottom:"]
}
