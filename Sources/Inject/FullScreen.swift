import AppKit
import ObjectiveC
import XCDriverCore

// Full screen and tiling for a copy that is never on screen. No Space is created: the window takes the screen's
// frame, reports the full-screen style, gets the notifications of a transition, loses its window buttons and, unless
// a toolbar stays on screen, gives the title bar's strip to the content, as measured on macOS 26. The menu bar, the
// Dock, `NSApp.presentationOptions` and the screen's visible frame stay as they are.

private struct ImitatedFullScreen {
    let frameBefore: NSRect
    /// Whether the content has no title bar over it now.
    var hasNoTitleBar = false
}

/// The windows that are in imitated full screen.
@MainActor private var fullScreens: [ObjectIdentifier: ImitatedFullScreen] = [:]

@MainActor
func isInImitatedFullScreen(_ window: NSWindow) -> Bool { fullScreens[ObjectIdentifier(window)] != nil }

/// AppKit's rule, from the public settings: the private `_currentlyAllowsFullScreenMode` answers yes even for a
/// window whose collection behaviour refuses full screen.
@MainActor
private func allowsFullScreen(_ window: NSWindow) -> Bool {
    let behavior = window.collectionBehavior
    return FullScreenRules.isAllowed(
        isPrimary: behavior.contains(.fullScreenPrimary),
        isRefused: !behavior.intersection([.fullScreenNone, .fullScreenAuxiliary]).isEmpty,
        isResizable: window.styleMask.contains(.resizable))
}

/// Replaces `toggleFullScreen:`, which must never reach AppKit's own: that one makes a Space on the desktop.
@MainActor
func imitateFullScreen() {
    UIKitApp.checkWindowClassIsLoaded()
    var unblocked: [String] = []
    for cls in [NSWindow.self, NSPanel.self] + shownClasses.compactMap({ NSClassFromString($0) }) {
        let toggle: @convention(block) (NSWindow, AnyObject?) -> Void = { window, _ in
            MainActor.assumeIsolated { toggleImitatedFullScreen(window) }
        }
        if !replaceAndProve(cls, "toggleFullScreen:", toggle) { unblocked.append("\(cls)") }
        imitateFullScreenState(of: cls)
    }
    imitateFrameView()
    leaveFullScreenOnClose()
    say("full screen imitated unblocked=\(unblocked)")
    if !unblocked.isEmpty { say("FATAL toggleFullScreen: not replaced: \(unblocked)"); _exit(94) }
}

/// A window that the app closes is not in full screen when it comes back.
@MainActor
private func leaveFullScreenOnClose() {
    NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: nil) { note in
        guard let window = note.object as? NSWindow else { return }
        MainActor.assumeIsolated {
            guard let left = fullScreens.removeValue(forKey: ObjectIdentifier(window)) else { return }
            updateTitleBar(of: window, hadNoTitleBar: left.hasNoTitleBar)
            window.setFrame(left.frameBefore, display: false)
        }
    }
}

/// What a window answers while it is in full screen, and the menu item's state.
@MainActor
private func imitateFullScreenState(of cls: AnyClass) {
    wrapReached(cls, "styleMask") { (original: IMP, selector) in
        typealias Fn = @convention(c) (NSWindow, Selector) -> UInt
        let styleMask = unsafeBitCast(original, to: Fn.self)
        return { (window: NSWindow) -> UInt in
            let mask = styleMask(window, selector)
            return MainActor.assumeIsolated { isInImitatedFullScreen(window) } ? mask | NSWindow.StyleMask.fullScreen.rawValue : mask
        } as @convention(block) (NSWindow) -> UInt
    }
    // Code that writes back the mask it read must not write the bit: AppKit raises outside a transition.
    wrapReached(cls, "setStyleMask:") { (original: IMP, selector) in
        typealias Fn = @convention(c) (NSWindow, Selector, UInt) -> Void
        let setStyleMask = unsafeBitCast(original, to: Fn.self)
        return { (window: NSWindow, mask: UInt) in
            let isImitated = MainActor.assumeIsolated { isInImitatedFullScreen(window) }
            setStyleMask(window, selector, isImitated ? mask & ~NSWindow.StyleMask.fullScreen.rawValue : mask)
        } as @convention(block) (NSWindow, UInt) -> Void
    }
    // A titled window is otherwise kept below the menu bar.
    wrapReached(cls, "constrainFrameRect:toScreen:") { (original: IMP, selector) in
        typealias Fn = @convention(c) (NSWindow, Selector, NSRect, NSScreen?) -> NSRect
        let constrain = unsafeBitCast(original, to: Fn.self)
        return { (window: NSWindow, frame: NSRect, screen: NSScreen?) -> NSRect in
            MainActor.assumeIsolated { isInImitatedFullScreen(window) } ? frame : constrain(window, selector, frame, screen)
        } as @convention(block) (NSWindow, NSRect, NSScreen?) -> NSRect
    }
    // AppKit greys the item out because this app may not come forward; the window's own answer is what the app set.
    wrapReached(cls, "validateMenuItem:") { (original: IMP, selector) in
        typealias Fn = @convention(c) (NSWindow, Selector, NSMenuItem) -> Bool
        let validate = unsafeBitCast(original, to: Fn.self)
        return { (window: NSWindow, item: NSMenuItem) -> Bool in
            guard item.action == #selector(NSWindow.toggleFullScreen(_:)) else { return validate(window, selector, item) }
            return MainActor.assumeIsolated {
                item.title = isInImitatedFullScreen(window) ? "Exit Full Screen" : "Enter Full Screen"
                return allowsFullScreen(window)
            }
        } as @convention(block) (NSWindow, NSMenuItem) -> Bool
    }
}

/// In real full screen the window cannot be resized. The title bar goes to a window of its own, and where no toolbar
/// stays on screen the window's content layout rect, from which AppKit derives the safe area, becomes the whole window.
@MainActor
private func imitateFrameView() {
    guard let themeFrame = NSClassFromString("NSThemeFrame"),
        themeFrame.instancesRespond(to: NSSelectorFromString("_contentLayoutRect")),
        themeFrame.instancesRespond(to: NSSelectorFromString("_didChangeContentLayoutRect")),
        themeFrame.instancesRespond(to: NSSelectorFromString("_isResizable"))
    else {
        say("FATAL AppKit's frame view has no title bar or resize methods to replace")
        _exit(94)
    }
    // AppKit resizes a window from its edges itself, unless the frame view says that it cannot be.
    wrapReached(themeFrame, "_isResizable") { (original: IMP, selector) in
        typealias Fn = @convention(c) (NSView, Selector) -> Bool
        let isResizable = unsafeBitCast(original, to: Fn.self)
        return { (frameView: NSView) -> Bool in
            let isFullScreen = MainActor.assumeIsolated { frameView.window.map(isInImitatedFullScreen) ?? false }
            return !isFullScreen && isResizable(frameView, selector)
        } as @convention(block) (NSView) -> Bool
    }
    wrapReached(themeFrame, "_contentLayoutRect") { (original: IMP, selector) in
        typealias Fn = @convention(c) (NSView, Selector) -> NSRect
        let contentLayoutRect = unsafeBitCast(original, to: Fn.self)
        return { (frameView: NSView) -> NSRect in
            let hasNoTitleBar = MainActor.assumeIsolated {
                frameView.window.map { fullScreens[ObjectIdentifier($0)]?.hasNoTitleBar == true } ?? false
            }
            return hasNoTitleBar ? frameView.bounds : contentLayoutRect(frameView, selector)
        } as @convention(block) (NSView) -> NSRect
    }
}

/// The app's own answer, from its window delegate: SwiftUI gives it from `windowToolbarFullScreenVisibility`.
@MainActor
private func wantsHiddenToolbar(_ window: NSWindow) -> Bool {
    let proposed: NSApplication.PresentationOptions = [.fullScreen, .autoHideMenuBar, .autoHideDock]
    let options = window.delegate?.window?(window, willUseFullScreenPresentationOptions: proposed) ?? proposed
    return options.contains(.autoHideToolbar)
}

/// The app can change what it asks for while in full screen, and AppKit has no public notice of that.
@MainActor
func updateFullScreenTitleBars() {
    for window in NSApp.windows {
        guard let fullScreen = fullScreens[ObjectIdentifier(window)] else { continue }
        updateTitleBar(of: window, hadNoTitleBar: fullScreen.hasNoTitleBar)
    }
}

/// Gives the window the title bar and window buttons that it has in the state it is in now.
@MainActor
private func updateTitleBar(of window: NSWindow, hadNoTitleBar: Bool) {
    let isFullScreen = isInImitatedFullScreen(window)
    for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
        window.standardWindowButton(button)?.isHidden = isFullScreen
    }
    let isWithoutTitleBar = isFullScreen && FullScreenRules.givesContentWholeWindow(
        hasVisibleToolbar: window.toolbar?.isVisible == true, isToolbarHiddenByApp: wantsHiddenToolbar(window))
    guard isWithoutTitleBar != hadNoTitleBar, let frameView = window.contentView?.superview else { return }
    fullScreens[ObjectIdentifier(window)]?.hasNoTitleBar = isWithoutTitleBar
    // The toolbar goes with the title bar, and must not take the clicks meant for the content.
    ((frameView as NSObject).value(forKey: "titlebarContainerView") as? NSView)?.isHidden = isWithoutTitleBar
    frameView.perform(NSSelectorFromString("_didChangeContentLayoutRect"))
    // A window that is never on screen keeps SwiftUI's old safe area until its size changes.
    let frame = window.frame
    for height in [frame.height - 1, frame.height] {
        window.setFrame(NSRect(origin: frame.origin, size: NSSize(width: frame.width, height: height)), display: true)
        frameView.layoutSubtreeIfNeeded()
    }
    say("title bar \(isWithoutTitleBar ? "gone" : "back") safeTop=\(window.contentView?.safeAreaInsets.top ?? -1)")
}

@MainActor
private func toggleImitatedFullScreen(_ window: NSWindow) {
    let id = ObjectIdentifier(window)
    func post(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: window) }
    if let fullScreen = fullScreens[id] {
        post(NSWindow.willExitFullScreenNotification)
        fullScreens[id] = nil
        updateTitleBar(of: window, hadNoTitleBar: fullScreen.hasNoTitleBar)
        window.setFrame(fullScreen.frameBefore, display: true)
        // A window that is never on screen lays its title bar out only when told to.
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        post(NSWindow.didExitFullScreenNotification)
    } else if allowsFullScreen(window), let screen = window.screen ?? NSScreen.main {
        post(NSWindow.willEnterFullScreenNotification)
        fullScreens[id] = ImitatedFullScreen(frameBefore: window.frame)
        window.setFrame(screen.frame, display: true)
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        updateTitleBar(of: window, hadNoTitleBar: false)
        post(NSWindow.didEnterFullScreenNotification)
    }
    say("imitated full screen \(isInImitatedFullScreen(window) ? "entered" : "left") frame=\(window.frame)")
}

/// What macOS adds to the menus of an app on screen: "Enter Full Screen" at the end of View, with AppKit's title
/// and shortcut, and the Window menu's tiling submenus, which are AppKit's own items. SwiftUI rebuilds its menus,
/// so this follows every update.
@MainActor
func addOnScreenMenuItems(to menu: NSMenu) {
    let isFullScreenItemWanted = UserDefaults.standard.object(forKey: "NSFullScreenMenuItemEverywhere") as? Bool ?? true
    if menu.title == "View", isFullScreenItemWanted,
        !menu.items.contains(where: { $0.action == #selector(NSWindow.toggleFullScreen(_:)) })
    {
        menu.addItem(.separator())
        let item = menu.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        item.keyEquivalentModifierMask = .function
        menu.update()
    }
    let tilingMenu = NSSelectorFromString("_windowTilingMenu")
    guard menu === NSApp.windowsMenu, let window = NSApp.keyWindow ?? NSApp.mainWindow, window.responds(to: tilingMenu),
        let tiling = window.perform(tilingMenu)?.takeUnretainedValue() as? NSMenu
    else { return }
    tiling.update()
    let zoom = menu.items.firstIndex { $0.action == #selector(NSWindow.performZoom(_:)) }
    var next = zoom.map { $0 + 1 } ?? menu.items.count
    // The submenus only: the headings share their titles, and the Option variants are alternates.
    for item in tiling.items where isOwnWindowTiling(item) {
        guard !menu.items.contains(where: { $0.title == item.title }), let copy = item.copy() as? NSMenuItem else { continue }
        menu.insertItem(copy, at: next)
        next += 1
    }
    menu.update()
}

private func isOwnWindowTiling(_ item: NSMenuItem) -> Bool {
    guard let items = item.submenu?.items.filter({ !$0.isSeparatorItem }), !items.isEmpty,
        !item.keyEquivalentModifierMask.contains(.option)
    else { return false }
    return items.allSatisfy { $0.action.map { FullScreenRules.tilingActions.contains(NSStringFromSelector($0)) } == true }
}
