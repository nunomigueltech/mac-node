import AppKit
import ObjectiveC

// Inserted into the app's own binary. Swizzles that keep a copy invisible, silent and unable to reach the desktop.

nonisolated(unsafe) var replyFD: Int32 = 1
let environment = ProcessInfo.processInfo.environment

func say(_ text: String) {
    let line = "HARNESS \(text)\n"
    _ = line.withCString { write(2, $0, strlen($0)) }
}

@_cdecl("harness_boot")
public func harnessBoot() {
    unsetenv("DYLD_INSERT_LIBRARIES")
    unsetenv("HARNESS")
    replyFD = dup(1)
    dup2(2, 1)
    setvbuf(stdout, nil, _IOLBF, 0)
    if environment["HARNESS_EMPTY_PREFERENCES"] != nil { emptyOwnPreferences() }
    separatePreferences("com.carrelwriter.clean-store", suffix: "-harness\(getpid())")
    MainActor.assumeIsolated {
        hideAllWindows()
        stayInBackground()
        blockAllDragStarts()
        fakeClipboard()
        blockTextExits()
        blockExits()
        interceptAllPopUps()
        // Set where the menu proof failed: the harness then draws its own menus and touches none of their parts.
        if environment["HARNESS_STAND_IN_MENUS"] == nil { RealMenu.install() }
        watchParentAndMemory()
        Server.shared.watchPopovers()
        Server.shared.watchActivationPoints()
        Server.shared.start()
        if let mode = environment["HARNESS_PROVE_VISIBLE"] { proveGuard(mode) }
    }
}

/// Replaces a method on this class only, adding an override when the class only inherits it.
/// Returns the new implementation, or nil when the class has no such method.
@discardableResult
func replace(_ cls: AnyClass, _ name: String, _ block: Any) -> IMP? {
    let selector = NSSelectorFromString(name)
    guard let method = class_getInstanceMethod(cls, selector) else { say("missing \(cls) \(name)"); return nil }
    let implementation = imp_implementationWithBlock(block)
    class_replaceMethod(cls, selector, implementation, method_getTypeEncoding(method))
    return implementation
}

/// What an earlier session of the slot saved in the copy's own preferences, before the app reads them. Only a live
/// copy's own domain, by its id: never the installed app's.
private func emptyOwnPreferences() {
    guard let bundleID = Bundle.main.bundleIdentifier,
          bundleID.wholeMatch(of: #/com\.carrelwriter\.live-[0-9]+/#) != nil else { return }
    UserDefaults.standard.removePersistentDomain(forName: bundleID)
    say("emptied the preferences of \(bundleID)")
}

func separatePreferences(_ suite: String, suffix: String) {
    let selector = NSSelectorFromString("initWithSuiteName:")
    guard let method = class_getInstanceMethod(UserDefaults.self, selector) else { return }
    typealias Fn = @convention(c) (Unmanaged<AnyObject>, Selector, NSString?) -> Unmanaged<AnyObject>?
    let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
    let block: @convention(block) (Unmanaged<AnyObject>, NSString?) -> Unmanaged<AnyObject>? = { me, name in
        original(me, selector, name.map { $0 as String == suite ? "\(suite)\(suffix)" as NSString : $0 })
    }
    method_setImplementation(method, imp_implementationWithBlock(block))
}

/// The real `setAlphaValue:`, kept only for the one deliberate proof of the guard.
nonisolated(unsafe) var realSetAlpha: IMP?

/// Every window starts transparent and click-through, and only known classes are ever ordered in.
@MainActor
func hideAllWindows() {
    let alpha = NSSelectorFromString("setAlphaValue:")
    if let method = class_getInstanceMethod(NSWindow.self, alpha) {
        typealias Fn = @convention(c) (AnyObject, Selector, CGFloat) -> Void
        realSetAlpha = method_getImplementation(method)
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        let block: @convention(block) (AnyObject, CGFloat) -> Void = { window, _ in original(window, alpha, 0) }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }
    let birth = NSSelectorFromString("initWithContentRect:styleMask:backing:defer:")
    if let method = class_getInstanceMethod(NSWindow.self, birth) {
        typealias Fn = @convention(c) (Unmanaged<AnyObject>, Selector, NSRect, UInt, UInt, Bool) -> Unmanaged<AnyObject>?
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        let block: @convention(block) (Unmanaged<AnyObject>, NSRect, UInt, UInt, Bool) -> Unmanaged<AnyObject>? = { me, rect, mask, backing, deferred in
            let result = original(me, birth, rect, mask, backing, deferred)
            if let object = result?.takeUnretainedValue() {
                MainActor.assumeIsolated { if let window = object as? NSWindow { hide(window) } }
            }
            return result
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }
    blockOrderingAtTheSource()
    stopSystemFades()
}

/// Tooltips and popovers fade in through the window server.
@MainActor
private func stopSystemFades() {
    UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 1_000_000_000])
    let show = NSSelectorFromString("showRelativeToRect:ofView:preferredEdge:")
    if let method = class_getInstanceMethod(NSPopover.self, show) {
        typealias Fn = @convention(c) (AnyObject, Selector, NSRect, AnyObject, Int) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        let block: @convention(block) (AnyObject, NSRect, AnyObject, Int) -> Void = { popover, rect, view, edge in
            MainActor.assumeIsolated { (popover as? NSPopover)?.animates = false }
            original(popover, show, rect, view, edge)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }
}

@MainActor
private func hide(_ window: NSWindow) {
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.animationBehavior = .none
}

/// Never a Dock icon, never activated: the policy is forced, and the app's own requests to come forward do nothing.
@MainActor
func stayInBackground() {
    let policy = NSSelectorFromString("setActivationPolicy:")
    if let method = class_getInstanceMethod(NSApplication.self, policy) {
        typealias Fn = @convention(c) (AnyObject, Selector, Int) -> Bool
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        let block: @convention(block) (AnyObject, Int) -> Bool = { app, _ in
            original(app, policy, NSApplication.ActivationPolicy.prohibited.rawValue)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }
    replace(NSApplication.self, "activateIgnoringOtherApps:", { (_: AnyObject, _: Bool) in } as @convention(block) (AnyObject, Bool) -> Void)
    replace(NSApplication.self, "activate", { (_: AnyObject) in } as @convention(block) (AnyObject) -> Void)
    replace(NSRunningApplication.self, "activateWithOptions:", { (_: AnyObject, _: UInt) -> Bool in false } as @convention(block) (AnyObject, UInt) -> Bool)
}

/// The app's copy and paste go to a board of its own; the writer's clipboard is never read or written. The find,
/// drag, font and ruler boards are shared with every app as well, so each gets its own too.
@MainActor
func fakeClipboard() {
    let name = "harness.clipboard.\(getpid())"
    let board = NSPasteboard(name: NSPasteboard.Name(name))
    board.clearContents()
    if let meta: AnyClass = object_getClass(NSPasteboard.self) {
        replace(meta, "generalPasteboard", { (_: AnyObject) -> AnyObject in board } as @convention(block) (AnyObject) -> AnyObject)
    }
    let selector = NSSelectorFromString("pasteboardWithName:")
    guard let method = class_getClassMethod(NSPasteboard.self, selector) else { return }
    typealias Fn = @convention(c) (AnyObject, Selector, NSString) -> NSPasteboard
    let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
    let shared = [NSPasteboard.Name.find.rawValue, NSPasteboard.Name.drag.rawValue, NSPasteboard.Name.font.rawValue, NSPasteboard.Name.ruler.rawValue]
    let block: @convention(block) (AnyObject, NSString) -> NSPasteboard = { cls, asked in
        if (asked as String) == NSPasteboard.Name.general.rawValue { return original(cls, selector, name as NSString) }
        return original(cls, selector, shared.contains(asked as String) ? "harness.\(asked).\(getpid())" as NSString : asked)
    }
    method_setImplementation(method, imp_implementationWithBlock(block))
}

/// A framework loaded after the start may bring window classes with ordering methods of their own, and
/// `UNUserNotificationCenter`: both blocks are run again over what is there now.
@MainActor
func blockWhatWasLoadedSinceTheStart() {
    blockOrderingAtTheSource()
    blockOtherProcesses()
}

/// The titles (empty when unknown) of the panels, sheets, alerts and modal windows blocked and not yet reported,
/// those of the app's start left out: the app asked something that nobody can answer.
nonisolated(unsafe) var blockedDialogs: [String] = []

/// Why something that the app was asked to do did not happen, where no call could return the reason; reported like a
/// blocked dialog.
nonisolated(unsafe) var unreportedFailures: [String] = []

private func noteBlockedDialog(_ what: String, _ dialog: AnyObject?) {
    say("BLOCKED \(what)")
    let title = MainActor.assumeIsolated {
        (dialog as? NSAlert)?.messageText ?? (dialog as? NSSavePanel)?.title ?? (dialog as? NSWindow)?.title
    }
    blockedDialogs.append(title ?? "")
}

/// Panels, alerts, printing and links would put something on the real desktop.
@MainActor
func blockExits() {
    func blocked(_ what: String) { say("BLOCKED \(what)") }
    // An NSAlert is drawn by this process, so AppKit runs it itself, in a window that stays hidden like every other.
    // Open and save panels are drawn by another process, so a stand-in answers them (see `standInForPanels`).
    blockModalLoopsButAlerts()
    standInForPanels { noteBlockedDialog($0, $1) }
    replace(NSPrintOperation.self, "runOperation", { (_: AnyObject) -> Bool in blocked("print"); return false } as @convention(block) (AnyObject) -> Bool)
    blockOtherProcesses()
    blockDesktopChanges()
    blockSharedSpelling()
    imitateFullScreen()
}

/// The modal loop of an alert and of a panel's stand-in runs, so that the app gets the answer given to it. Any
/// other stays blocked and reported.
@MainActor
private func blockModalLoopsButAlerts() {
    let selector = NSSelectorFromString("runModalForWindow:")
    guard let method = class_getInstanceMethod(NSApplication.self, selector) else { say("FATAL no runModalForWindow:"); _exit(94) }
    typealias Fn = @convention(c) (AnyObject, Selector, NSWindow) -> Int
    let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
    let block: @convention(block) (AnyObject, NSWindow) -> Int = { app, window in
        let isPanelStandIn = MainActor.assumeIsolated { window.delegate is PanelStandIn }
        guard NSStringFromClass(type(of: window)) == alertWindowClass || isPanelStandIn else {
            noteBlockedDialog("runModalForWindow \(type(of: window))", window)
            return NSApplication.ModalResponse.abort.rawValue
        }
        return original(app, selector, window)
    }
    method_setImplementation(method, imp_implementationWithBlock(block))
}

/// The actions of the Spelling panel's controls that change or open something outside the copy: the user's dictionary
/// (Learn) and Dictionary (Define).
let spellingPanelActions = ["_learn:", "_define:"]
/// Also the text view's own "Learn Spelling".
let sharedSpellingActions = spellingPanelActions + ["learnSpelling:"]

/// What writes the user's dictionary: the public ways to learn and forget a word, which text views use too, and the
/// one method through which they and the Spelling panel reach the spell server.
private let dictionaryWriters = [
    "learnWord:", "unlearnWord:", "forgetWord:", "learnWord:language:", "forgetWord:language:",
    "_learnOrForgetOrInvalidate:word:dictionary:language:ephemeral:",
]

@MainActor
private func blockSharedSpelling() {
    let unblocked = (spellingPanelActions + dictionaryWriters).filter { name in
        // Returns nil for those that return an object; the others ignore it.
        let block: @convention(block) (AnyObject) -> AnyObject? = { _ in
            say("BLOCKED \(name)")
            return nil
        }
        return !replaceAndProve(NSSpellChecker.self, name, block)
    }
    say("shared spelling blocked unblocked=\(unblocked)")
    if !unblocked.isEmpty { say("FATAL shared spelling not blocked: \(unblocked)"); _exit(94) }
    keepSpellingLanguageInTheCopy()
    keepIgnoredWordsInTheCopy()
}

/// Replaces the method and checks that a message to the class now reaches the block.
func replaceAndProve(_ cls: AnyClass, _ name: String, _ block: Any) -> Bool {
    guard let ours = replace(cls, name, block) else { return false }
    return class_getInstanceMethod(cls, NSSelectorFromString(name)).map(method_getImplementation) == ours
}

/// Finder, other apps and Notification Center are other processes: what they show is on the real desktop.
@MainActor
private func blockOtherProcesses() {
    var count = 0
    var unblocked: [String] = []
    func put(_ cls: AnyClass, _ name: String, _ block: Any) {
        count += 1
        if !replaceAndProve(cls, name, block) { unblocked.append("\(cls).\(name)") }
    }
    func refusal(_ name: String) -> NSError {
        say("BLOCKED \(name)")
        return NSError(domain: "harness", code: 1, userInfo: [NSLocalizedDescriptionKey: "Not available in a live app"])
    }
    /// The caller waits for its completion handler, which AppKit also calls on a queue of its own.
    func answer(_ work: @escaping @Sendable () -> Void) { DispatchQueue.global().async(execute: work) }

    put(NSWorkspace.self, "openURL:", { (_: AnyObject, _: AnyObject?) -> Bool in say("BLOCKED openURL:"); return true } as @convention(block) (AnyObject, AnyObject?) -> Bool)
    put(NSWorkspace.self, "activateFileViewerSelectingURLs:", { (_: AnyObject, _: AnyObject?) in say("BLOCKED activateFileViewerSelectingURLs:") } as @convention(block) (AnyObject, AnyObject?) -> Void)
    // These ignore their arguments, so each block takes only the receiver.
    for name in [
        "selectFile:inFileViewerRootedAtPath:", "showSearchResultsForQueryString:", "openFile:", "openFile:withApplication:",
        "openFile:withApplication:andDeactivate:", "openFile:fromImage:at:inView:", "openTempFile:", "launchApplication:",
        "launchApplication:showIcon:autolaunch:", "launchAppWithBundleIdentifier:options:additionalEventParamDescriptor:launchIdentifier:",
        "openURLs:withAppBundleIdentifier:options:additionalEventParamDescriptor:launchIdentifiers:",
    ] {
        put(NSWorkspace.self, name, { (_: AnyObject) -> Bool in say("BLOCKED \(name)"); return false } as @convention(block) (AnyObject) -> Bool)
    }
    for name in [
        "launchApplicationAtURL:options:configuration:error:", "openURL:options:configuration:error:",
        "openURLs:withApplicationAtURL:options:configuration:error:",
    ] {
        put(NSWorkspace.self, name, { (_: AnyObject) -> AnyObject? in say("BLOCKED \(name)"); return nil } as @convention(block) (AnyObject) -> AnyObject?)
    }
    typealias Opened = @convention(block) (AnyObject?, NSError?) -> Void
    for name in ["openApplicationAtURL:configuration:completionHandler:", "openURL:configuration:completionHandler:"] {
        put(NSWorkspace.self, name, { (_: AnyObject, _: AnyObject?, _: AnyObject?, done: Opened?) in
            let error = refusal(name)
            answer { done?(nil, error) }
        } as @convention(block) (AnyObject, AnyObject?, AnyObject?, Opened?) -> Void)
    }
    let openWith = "openURLs:withApplicationAtURL:configuration:completionHandler:"
    put(NSWorkspace.self, openWith, { (_: AnyObject, _: AnyObject?, _: AnyObject?, _: AnyObject?, done: Opened?) in
        let error = refusal(openWith)
        answer { done?(nil, error) }
    } as @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?, Opened?) -> Void)

    // The Help button of an alert opens Help Viewer.
    put(NSHelpManager.self, "openHelpAnchor:inBook:", { (_: AnyObject, _: AnyObject?, _: AnyObject?) in say("BLOCKED openHelpAnchor:inBook:") } as @convention(block) (AnyObject, AnyObject?, AnyObject?) -> Void)
    put(NSApplication.self, "showHelp:", { (_: AnyObject, _: AnyObject?) in say("BLOCKED showHelp:") } as @convention(block) (AnyObject, AnyObject?) -> Void)

    // Only an app that loads the framework has the class, and the harness does not link it.
    let notifications: AnyClass? = NSClassFromString("UNUserNotificationCenter")
    if let notifications {
        typealias Granted = @convention(block) (Bool, NSError?) -> Void
        let authorize = "requestAuthorizationWithOptions:completionHandler:"
        put(notifications, authorize, { (_: AnyObject, _: UInt, done: Granted?) in
            let error = refusal(authorize)
            answer { done?(false, error) }
        } as @convention(block) (AnyObject, UInt, Granted?) -> Void)
        typealias Added = @convention(block) (NSError?) -> Void
        let add = "addNotificationRequest:withCompletionHandler:"
        put(notifications, add, { (_: AnyObject, _: AnyObject?, done: Added?) in
            let error = refusal(add)
            answer { done?(error) }
        } as @convention(block) (AnyObject, AnyObject?, Added?) -> Void)
    }
    say("other processes blocked=\(count) notifications=\(notifications == nil ? "not-loaded" : "loaded") unblocked=\(unblocked)")
    if !unblocked.isEmpty { say("FATAL ways to other processes not blocked: \(unblocked)"); _exit(94) }
}

/// These change what the owner of the desktop sees: other apps hidden or shown, a Space of its own, a Dock tile.
/// `_setNeedsZoom:` is the green button's action, which enters full screen.
let desktopChangingActions = [
    "hideOtherApplications:", "unhideAllApplications:", "miniaturizeAll:", "miniaturize:",
    "performMiniaturize:", "_setNeedsZoom:",
]

/// Replaces them for every way to them: menu, key equivalent and window button.
@MainActor
private func blockDesktopChanges() {
    let windowClasses = [NSWindow.self, NSPanel.self] + shownClasses.compactMap { NSClassFromString($0) }
    var unblocked: [String] = []
    for name in desktopChangingActions {
        let selector = NSSelectorFromString(name)
        let isApplicationAction = class_getInstanceMethod(NSApplication.self, selector) != nil
        for cls in isApplicationAction ? [NSApplication.self] : windowClasses {
            let block: @convention(block) (AnyObject, AnyObject?) -> Void = { _, _ in say("BLOCKED \(name)") }
            if !replaceAndProve(cls, name, block) { unblocked.append("\(cls).\(name)") }
        }
    }
    // Window > Zoom presses the green button, whose action is blocked above; the window is zoomed in place instead.
    for cls in windowClasses {
        replace(cls, "performZoom:", { (window: NSWindow, sender: AnyObject?) in MainActor.assumeIsolated { window.zoom(sender) } }
            as @convention(block) (NSWindow, AnyObject?) -> Void)
    }
    say("desktop changes blocked=\(desktopChangingActions.count) unblocked=\(unblocked)")
    if !unblocked.isEmpty { say("FATAL desktop changes not blocked: \(unblocked)"); _exit(94) }
}

/// Menu actions that another process serves, on the real desktop or through its speakers: Look Up and Translate,
/// web search, sharing, Writing Tools, speech, AutoFill, dictation, the character viewer and Help.
let otherProcessActions = [
    "_rvMenuItemAction", "_searchWithGoogleFromMenu:", "_performStandardShareMenuItem:", "showWritingTools:",
    "startSpeaking:", "stopSpeaking:", "_handleInsertFromContactsCommand:", "_handleInsertFromPasswordsCommand:",
    "_handleInsertFromCreditCardsCommand:", "startDictation:", "orderFrontCharacterPalette:", "showHelp:",
]

nonisolated(unsafe) var capturedMenu: NSMenu? { didSet { highlightedMenuPath = [] } }
/// The highlighted item of the open menu, after the items whose open submenus lead to it (see `MenuArrows`).
nonisolated(unsafe) var highlightedMenuPath: [Int] = [] { didSet { tellDelegatesOfOpenMenus() } }
/// Where the open menu was asked for, and how.
nonisolated(unsafe) var openMenuAnchor: NSPoint?
nonisolated(unsafe) var openMenuPlacement = MenuPlacement.atPointer

/// Keeps the menu that was asked onto the screen at the pointer, as the open one.
@MainActor
private func capture(_ menu: NSMenu?, _ placement: MenuPlacement = .atPointer) {
    // AppKit lets the delegate fill the menu before it shows it.
    if let menu { Server.shared.refresh(menu) }
    openMenuAnchor = Commands.lastPoint
    openMenuPlacement = placement
    capturedMenu = menu
}

/// A click on an AppKit pop-up button, as the one of the Spelling panel, reaches the screen through none of NSMenu's
/// own methods, so the button's tracking is replaced too. Without that its menu's window is never ordered in.
@MainActor
private func interceptPopUpButtons() {
    replace(NSPopUpButtonCell.self, "trackMouse:inRect:ofView:untilMouseUp:", { (cell: NSPopUpButtonCell, _: NSEvent, frame: NSRect, view: NSView, _: Bool) -> Bool in
        MainActor.assumeIsolated {
            // As AppKit does before it shows the menu: an app may fill it only then.
            NotificationCenter.default.post(name: NSPopUpButtonCell.willPopUpNotification, object: cell)
            if let button = view as? NSPopUpButton {
                NotificationCenter.default.post(name: NSPopUpButton.willPopUpNotification, object: button)
            }
            capture(cell.menu, .popUpButton(cell, frame: frame, in: view))
            if !cell.pullsDown, cell.indexOfSelectedItem >= 0 { highlightedMenuPath = [cell.indexOfSelectedItem] }
        }
        return true
    } as @convention(block) (NSPopUpButtonCell, NSEvent, NSRect, NSView, Bool) -> Bool)
}

/// Every way NSMenu has to put itself on screen hands the menu to the harness instead. Nothing is ever drawn.
@MainActor
func interceptAllPopUps() {
    interceptPopUpButtons()
    for (cls, isClass) in [(NSMenu.self as AnyClass, false), (object_getClass(NSMenu.self)!, true)] {
        var count: UInt32 = 0
        guard let list = class_copyMethodList(cls, &count) else { continue }
        defer { free(list) }
        for index in 0..<Int(count) {
            let name = NSStringFromSelector(method_getName(list[index]))
            guard name.hasPrefix("popUp") || name.hasPrefix("_popUp") else { continue }
            let ours = imp_implementationWithBlock(makePopUpBlock(name, isClass: isClass))
            replacedPopUps.append((list[index], method_setImplementation(list[index], ours), ours))
        }
    }
}

/// What takes the place of one of NSMenu's ways onto the screen. The two ways that say where the menu lies keep that,
/// for the picture.
private func makePopUpBlock(_ name: String, isClass: Bool) -> Any {
    switch name {
    case relativeToRectSelector where !isClass:
        return { (menu: NSMenu, rect: NSRect, view: NSView, width: CGFloat, flags: UInt, provider: AnyObject?) in
            MainActor.assumeIsolated {
                capture(menu, .relativeToRect(rect, in: view, width: width, flags: flags, selectedIndexProvider: provider))
            }
        } as @convention(block) (NSMenu, NSRect, NSView, CGFloat, UInt, AnyObject?) -> Void
    case "popUpMenuPositioningItem:atLocation:inView:" where !isClass:
        return { (menu: NSMenu, item: NSMenuItem?, location: NSPoint, view: NSView?) -> Bool in
            MainActor.assumeIsolated {
                capture(menu, .positioningItem(item, at: location, in: view))
                highlightAtStart(item)
            }
            return false
        } as @convention(block) (NSMenu, NSMenuItem?, NSPoint, NSView?) -> Bool
    default:
        // A class method gets the menu as its first argument; an instance method is the menu.
        return { (me: AnyObject, first: AnyObject?) -> Int in
            MainActor.assumeIsolated {
                capture((isClass ? first : me) as? NSMenu)
                highlightAtStart(first as? NSMenuItem)
            }
            return 0
        } as @convention(block) (AnyObject, AnyObject?) -> Int
    }
}

/// A menu asked to open with an item under the pointer starts highlighted there.
@MainActor
private func highlightAtStart(_ item: NSMenuItem?) {
    if let item, let index = capturedMenu?.items.firstIndex(of: item) { highlightedMenuPath = [index] }
}

/// AppKit's window for an `NSAlert`, SwiftUI's alerts and confirmation dialogs among them.
let alertWindowClass = "_NSAlertPanel"

/// The block at the source. A tooltip has been seen to become visible although its alpha was forced to 0 (the window
/// server fades it in), so forcing alpha is not enough: a window is ordered in only if its class is one the app is
/// known to use, and then only transparent. Tooltips, drag images, menus, other system panels and unknown classes never are.
let shownClasses: Set<String> = [
    alertWindowClass,
    // Drawn by this process; the words in it come from the spell server, which only reads them.
    "NSSpellingPanel",
    "NSWindow", "NSPanel", "SwiftUI.AppKitWindow", "AppKitWindow", "_NSPopoverWindow", "SwiftUI.SheetWindow",
    "SheetPresentationWindow", "SwiftUI.SheetPresentationWindow",
]

nonisolated(unsafe) var classesSeen = Set<String>()
/// NSWindow's own ordering, kept only for the one deliberate proof of the watchdog.
nonisolated(unsafe) var realOrderWindow: IMP?

@MainActor
func mayShow(_ window: AnyObject) -> Bool {
    if RealMenu.keep(window) { return false }
    let name = NSStringFromClass(type(of: window))
    let allowed = shownClasses.contains(name)
    if classesSeen.insert(name).inserted { say("window class=\(name) \(allowed ? "shown-transparent" : "NEVER ORDERED IN")") }
    if allowed, let window = window as? NSWindow { hide(window) }
    return allowed
}

nonisolated(unsafe) var installed = Set<Int>()

let orderingSelectors = ["orderWindow:relativeTo:", "orderFront:", "orderBack:", "makeKeyAndOrderFront:", "orderFrontRegardless", "addChildWindow:ordered:"]

/// Which ordering calls on this class reach the block now: something loaded later may have replaced a method.
func blockReport(_ cls: AnyClass) -> String {
    orderingSelectors.map { name in
        guard let method = class_getInstanceMethod(cls, NSSelectorFromString(name)) else { return "\(name)=none" }
        return "\(name)=\(installed.contains(Int(bitPattern: UnsafeRawPointer(method_getImplementation(method)))) ? "ours" : "NOT-OURS")"
    }.joined(separator: " ")
}

/// Wraps the method a message to this class actually reaches, each one once: an inherited method is the same
/// `Method` as its owner's, and a list of declared methods can hold a second, unused entry for a selector.
@discardableResult
func wrapReached(_ cls: AnyClass, _ name: String, _ make: (IMP, Selector) -> Any) -> Bool {
    let selector = NSSelectorFromString(name)
    guard let method = class_getInstanceMethod(cls, selector) else { say("missing \(cls) \(name)"); return false }
    guard wrappedOnce.insert(method).inserted else { return false }
    let ours = imp_implementationWithBlock(make(method_getImplementation(method), selector))
    method_setImplementation(method, ours)
    installed.insert(Int(bitPattern: UnsafeRawPointer(ours)))
    return true
}

nonisolated(unsafe) var wrappedOnce = Set<Method>()

@MainActor
func blockOrderingAtTheSource() {
    var count: UInt32 = 0
    guard let all = objc_copyClassList(&count) else { say("FATAL no class list"); _exit(94) }
    var classes: [AnyClass] = []
    // Raw pointers: reading the list as objects sends `retain` to every class, and one system class traps on it.
    let raw = UnsafeRawPointer(OpaquePointer(all)).assumingMemoryBound(to: UnsafeRawPointer.self)
    let window = unsafeBitCast(NSWindow.self as AnyClass, to: UnsafeRawPointer.self)
    for index in 0..<Int(count) {
        var current: AnyClass? = unsafeBitCast(raw[index], to: AnyClass.self)
        while let cls = current {
            if unsafeBitCast(cls, to: UnsafeRawPointer.self) == window {
                classes.append(unsafeBitCast(raw[index], to: AnyClass.self))
                break
            }
            current = class_getSuperclass(cls)
        }
    }
    // The scan has been seen to yield no NSWindow, which left its own ordering methods unwrapped. Add the
    // base classes by name, whatever the scan says.
    for base: AnyClass in [NSWindow.self, NSPanel.self] + shownClasses.compactMap({ NSClassFromString($0) }) where !classes.contains(where: { $0 == base }) {
        say("source block: the scan missed \(NSStringFromClass(base))")
        classes.append(base)
    }
    if realOrderWindow == nil, let meta = NSClassFromString("NSWindow"),
       let method = class_getInstanceMethod(meta, NSSelectorFromString("orderWindow:relativeTo:")) {
        realOrderWindow = method_getImplementation(method)
    }
    var wrapped = 0
    for cls in classes {
        wrapReached(cls, "setAlphaValue:", { imp, selector in
            typealias Fn = @convention(c) (AnyObject, Selector, CGFloat) -> Void
            let original = unsafeBitCast(imp, to: Fn.self)
            return { window, _ in original(window, selector, 0) } as @convention(block) (AnyObject, CGFloat) -> Void
        })
        if wrapReached(cls, "orderWindow:relativeTo:", { imp, selector in
            typealias Fn = @convention(c) (AnyObject, Selector, Int, Int) -> Void
            let original = unsafeBitCast(imp, to: Fn.self)
            return { window, place, other in
                // 0 is "order out", which always passes.
                if place != 0, !MainActor.assumeIsolated({ mayShow(window) }) { return }
                original(window, selector, place, other)
            } as @convention(block) (AnyObject, Int, Int) -> Void
        }) { wrapped += 1 }
        for name in ["orderFront:", "orderBack:", "makeKeyAndOrderFront:"] {
            if wrapReached(cls, name, { imp, selector in
                typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
                let original = unsafeBitCast(imp, to: Fn.self)
                return { window, sender in
                    if !MainActor.assumeIsolated({ mayShow(window) }) { return }
                    original(window, selector, sender)
                } as @convention(block) (AnyObject, AnyObject?) -> Void
            }) { wrapped += 1 }
        }
        if wrapReached(cls, "orderFrontRegardless", { imp, selector in
            typealias Fn = @convention(c) (AnyObject, Selector) -> Void
            let original = unsafeBitCast(imp, to: Fn.self)
            return { window in
                if !MainActor.assumeIsolated({ mayShow(window) }) { return }
                original(window, selector)
            } as @convention(block) (AnyObject) -> Void
        }) { wrapped += 1 }
        if wrapReached(cls, "addChildWindow:ordered:", { imp, selector in
            typealias Fn = @convention(c) (AnyObject, Selector, AnyObject, Int) -> Void
            let original = unsafeBitCast(imp, to: Fn.self)
            return { parent, child, place in
                if !MainActor.assumeIsolated({ mayShow(child) }) { return }
                original(parent, selector, child, place)
            } as @convention(block) (AnyObject, AnyObject, Int) -> Void
        }) { wrapped += 1 }
    }
    say("source block: windowClasses=\(classes.count) wrappedMethods=\(wrapped)")
    // No copy goes on unless every ordering call on the two base classes lands in the block.
    for cls in [NSWindow.self, NSPanel.self] as [AnyClass] {
        let report = blockReport(cls)
        if report.contains("NOT-OURS") || report.contains("=none") { say("FATAL block incomplete on \(NSStringFromClass(cls)): \(report)"); _exit(94) }
    }
}

final class UnknownProofPanel: NSPanel {}
final class UnknownProofWindow: NSWindow {}

nonisolated(unsafe) var proofFinished = false

/// The menu proof; ends the process with what it found.
@MainActor
private func proveMenus(over window: NSWindow?) -> Never {
    say("PROVE menu presenting")
    let problem = if let window { RealMenu.findProofProblem(over: window) } else { "the app had no window" as String? }
    say(problem.map { "PROVE menu failed: \($0)" } ?? "PROVE menu passed")
    proofFinished = true
    _exit(problem == nil ? 0 : 93)
}

/// Two deliberate proofs, each with red 40-point squares in a corner. `block`: a panel and a window of classes of our
/// own are shown every public way with alpha 1, one of them as a child of the app's window; the block must refuse both
/// by name and keep them out of the window server. `guard`: the block is stepped around with AppKit's own saved
/// methods; the watchdog must end the process. A verdict is what the log says, never an exit code alone.
@MainActor
func proveGuard(_ mode: String) {
    // A proof that never ran must not look like one that held (with no input the server quits first).
    atexit {
        if !proofFinished {
            fputs("HARNESS PROVE FAILED: the process ended before the proof finished\n", stderr)
            _exit(93)
        }
    }
    func listed(_ window: NSWindow) -> Bool {
        let all = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        return window.windowNumber > 0 && all.contains { ($0[kCGWindowNumber as String] as? Int) == window.windowNumber }
    }
    // The proof needs the app's own window in the window server. After the deadline it runs anyway, and fails.
    let deadline = Date(timeIntervalSinceNow: 30)
    let timer = Timer(timeInterval: 0.2, repeats: true) { timer in
        MainActor.assumeIsolated {
            let hasOwnWindow = NSApp.windows.contains { $0.isVisible && listed($0) }
            guard hasOwnWindow || Date() > deadline else { return }
            timer.invalidate()
            let rect = NSRect(x: 0, y: 0, width: 40, height: 40)
            func make(_ kind: NSWindow.Type) -> NSWindow {
                let window = kind.init(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.backgroundColor = .systemRed
                return window
            }
            let own = NSApp.windows.first { $0.isVisible && listed($0) } ?? NSApp.windows.first { $0.isVisible }
            say("PROVE \(mode) showing at utc=\(Date().ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true)))")
            if mode == "menu" { proveMenus(over: own) }
            var proofs: [NSWindow] = []
            if mode == "block" {
                let panel = make(UnknownProofPanel.self), child = make(UnknownProofWindow.self)
                proofs = [panel, child]
                say("PROVE diag \(blockReport(UnknownProofPanel.self))")
                for window in proofs {
                    window.orderFrontRegardless()
                    window.orderFront(nil)
                    window.makeKeyAndOrderFront(nil)
                    window.order(.above, relativeTo: 0)
                }
                own?.addChildWindow(child, ordered: .above)
                say("PROVE diag childAdded parent=\(own.map { NSStringFromClass(Swift.type(of: $0)) } ?? "none")")
                proofs.forEach { $0.alphaValue = 1 }
            } else if let realOrderWindow, let realSetAlpha {
                let window = make(NSWindow.self)
                proofs = [window]
                typealias Order = @convention(c) (AnyObject, Selector, Int, Int) -> Void
                unsafeBitCast(realOrderWindow, to: Order.self)(window, NSSelectorFromString("orderWindow:relativeTo:"), 1, 0)
                typealias Alpha = @convention(c) (AnyObject, Selector, CGFloat) -> Void
                unsafeBitCast(realSetAlpha, to: Alpha.self)(window, NSSelectorFromString("setAlphaValue:"), 1)
            }
            CATransaction.flush()
            let keep = Timer(timeInterval: 2, repeats: false) { _ in
                MainActor.assumeIsolated {
                    let onScreen = proofs.map(listed)
                    if let own {
                        say("PROVE \(mode) appWindow class=\(NSStringFromClass(Swift.type(of: own))) visible=\(own.isVisible) onScreenInServer=\(listed(own)) alpha=\(own.alphaValue)")
                    } else {
                        say("PROVE \(mode) appWindow none")
                    }
                    let shown = onScreen.contains(true) || proofs.isEmpty
                    for database in Harness.openDatabases() {
                        say("PROVE \(mode) database temporary=\(database.isTemporary) path=\(database.path)")
                    }
                    say("PROVE \(mode) alive 2 s after showing: windows=\(proofs.count) each=\(onScreen) visibleToAppKit=\(proofs.map(\.isVisible)) onScreenInServer=\(shown)")
                    proofs.forEach { $0.orderOut(nil) }
                    proofFinished = true
                    _exit(mode == "block" && !shown ? 0 : 93)
                }
            }
            RunLoop.main.add(keep, forMode: .common)
        }
    }
    RunLoop.main.add(timer, forMode: .common)
}
