import AppKit
import ObjectiveC

// The system's own menu for the picture: AppKit presents the captured menu with its tracking session made inert and
// its windows never ordered in, Core Animation's renderer draws them, and the menu is cancelled again. Nothing stays
// open between two pictures; what is open and highlighted stays the harness's own state. Every private part used
// here is listed in docs/private-macos-parts.md.

/// How the app asked for the open menu, so that AppKit can be asked the same way again and puts it where it would.
enum MenuPlacement {
    /// A context menu, and any way that is not one of those below: it lies at the pointer.
    case atPointer
    /// The app's own `popUp(positioning:at:in:)`.
    case positioningItem(NSMenuItem?, at: NSPoint, in: NSView?)
    /// SwiftUI's `Menu` and menu-style `Picker`.
    case relativeToRect(NSRect, in: NSView, width: CGFloat, flags: UInt, selectedIndexProvider: AnyObject?)
    /// An AppKit pop-up or pull-down button.
    case popUpButton(NSPopUpButtonCell, frame: NSRect, in: NSView)
}

/// What `interceptAllPopUps` replaced, to put AppKit's own methods back while a menu is presented.
nonisolated(unsafe) var replacedPopUps: [(method: Method, original: IMP, ours: IMP)] = []

let relativeToRectSelector = "_popUpMenuRelativeToRect:inView:width:flags:selectedItemIndexProvider:"

@MainActor
enum RealMenu {
    private static let popupClass = "NSPopupMenuWindow"
    private static let glassClassSuffix = "_NSGlassEffectWindow"

    /// The tracking session's methods that would start an event loop, event monitors or take the key focus, by class.
    private static let trackingMethods = [
        "NSMenuTrackingSession": [
            "startRunningMenuEventLoop:", "startMonitoringEvents:", "startGestureRecognizersAndEventMonitors:",
            "_setupMenuTracking", "sendBeginTrackingNotifications", "sendEndTrackingNotifications",
            "_startGestureRecognizers:",
        ],
        "NSContextMenuTrackingSession": ["startMonitoringEvents:"],
    ]

    /// The private parts that this macOS lacks; nil until `install` ran, which it does not in a copy that draws
    /// stand-ins.
    private static var missingParts: [String]?
    private static var isPresenting = false
    /// The menu windows that AppKit asked to order in during the presentation, popup windows and their glass.
    private static var askedWindows: [NSWindow] = []

    static func install() {
        var missing: [String] = []
        for (name, selectors) in trackingMethods {
            for selector in selectors {
                // The argument, where there is one, is ignored: the block takes the receiver only.
                let block: @convention(block) (AnyObject) -> Void = { _ in }
                if NSClassFromString(name).map({ replaceAndProve($0, selector, block) }) != true {
                    missing.append("\(name).\(selector)")
                }
            }
        }
        // AppKit reaches the window server by the public ordering methods, which `mayShow` refuses, and by this one.
        let order = NSSelectorFromString("_reallyDoOrderWindow:")
        if let method = class_getInstanceMethod(NSWindow.self, order) {
            typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
            let block: @convention(block) (AnyObject, AnyObject?) -> Void = { window, options in
                if !MainActor.assumeIsolated({ keep(window) }) { original(window, order, options) }
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        } else {
            missing.append("NSWindow._reallyDoOrderWindow:")
        }
        #if DEBUG
            if environment["MACNODE_DEV_MENU_FAULT"] == "missing" { missing.append("NSMenuTrackingSession.madeUpPart:") }
        #endif
        missingParts = missing
        if !missing.isEmpty { say("menus are drawn by the harness, missing \(missing)") }
    }

    /// Whether this is a menu's window, which is never ordered in, and is remembered while a menu is presented.
    static func keep(_ window: AnyObject) -> Bool {
        let name = NSStringFromClass(Swift.type(of: window))
        guard name == popupClass || name.hasSuffix(glassClassSuffix), let window = window as? NSWindow else {
            return false
        }
        if isPresenting, !askedWindows.contains(window) { askedWindows.append(window) }
        return true
    }

    /// Has AppKit present the open menus, hands `draw` their windows, each popup's glass before it, and cancels the
    /// menu again. Returns nil when that went well, else why the menus are not drawn by AppKit.
    static func present(
        _ chain: [NSMenu], path: [Int], placement: MenuPlacement, pointer: NSPoint, appearance: NSAppearance,
        draw: @escaping (_ windows: [NSWindow], _ popups: [NSWindow]) -> Void
    ) -> String? {
        guard let missingParts else { return "the check of the menus failed on this macOS" }
        guard missingParts.isEmpty else { return "missing \(missingParts.joined(separator: ", "))" }
        guard let root = chain.first else { return nil }
        // AppKit presents no window for an empty menu.
        guard root.numberOfItems > 0 else { return nil }
        let oldAppearance = root.appearance
        // The delegates were told and asked by the harness already; AppKit would do both again for each picture.
        let delegates = chain.map { ($0, $0.delegate) }
        for (menu, _) in delegates { menu.delegate = nil }
        root.appearance = appearance
        for replaced in replacedPopUps { method_setImplementation(replaced.method, replaced.original) }
        askedWindows = []
        isPresenting = true
        var problem: String?
        let exception = caught {
            open(root, placement, pointer: pointer)
            var popups = askedPopups()
            for (level, menu) in chain.enumerated() {
                guard popups.count == level + 1, let impl = Call.object(popups[level], "associatedImpl") else {
                    problem = "no window for menu level \(level): \(popups.count) popup windows"
                    return
                }
                let index = path.indices.contains(level) && menu.items.indices.contains(path[level]) ? path[level] : nil
                if let index { problem = highlight(index, impl) }
                guard problem == nil else { return }
                guard level + 1 < chain.count else {
                    // AppKit highlights the first item of a submenu that it opens.
                    if index == nil, level > 0 { problem = send("unhighlightItemIfNeeded", impl) }
                    break
                }
                problem = send("openSubmenuFromHighlightedItem", impl)
                guard problem == nil else { return }
                popups = askedPopups()
            }
            guard problem == nil else { return }
            for window in askedWindows {
                window.layoutIfNeeded()
                window.displayIfNeeded()
            }
            CATransaction.flush()
            // Each popup's glass is a window of its own around the same centre, drawn below it.
            let glasses = askedWindows.filter { !popups.contains($0) }
            draw(popups.flatMap { popup in
                glasses.filter { abs($0.frame.midX - popup.frame.midX) < 2 && abs($0.frame.midY - popup.frame.midY) < 2 } + [popup]
            }, popups)
        }
        let closingException = caught { root.cancelTrackingWithoutAnimation() }
        isPresenting = false
        askedWindows = []
        for replaced in replacedPopUps { method_setImplementation(replaced.method, replaced.ours) }
        root.appearance = oldAppearance
        for (menu, delegate) in delegates { menu.delegate = delegate }
        return exception ?? problem ?? closingException
    }

    private static func askedPopups() -> [NSWindow] {
        askedWindows.filter { NSStringFromClass(Swift.type(of: $0)) == popupClass }
    }

    /// Asks AppKit for the menu as the app did. A view that left its window since then is no longer asked.
    private static func open(_ menu: NSMenu, _ placement: MenuPlacement, pointer: NSPoint) {
        switch placement {
        case .positioningItem(let item, let location, let view) where view == nil || view?.window != nil:
            menu.popUp(positioning: item, at: location, in: view)
        case .relativeToRect(let rect, let view, let width, let flags, let provider) where view.window != nil:
            typealias Fn = @convention(c) (AnyObject, Selector, NSRect, NSView, CGFloat, UInt, AnyObject?) -> Void
            let selector = NSSelectorFromString(relativeToRectSelector)
            unsafeBitCast(menu.method(for: selector), to: Fn.self)(menu, selector, rect, view, width, flags, provider)
        case .popUpButton(let cell, let frame, let view) where view.window != nil:
            // A pop-up button's menu lies with its selected item over the button, a pull-down button's below it.
            let top = view.isFlipped ? frame.minY : frame.maxY
            let bottom = view.isFlipped ? frame.maxY : frame.minY
            menu.popUp(
                positioning: cell.pullsDown ? nil : cell.selectedItem,
                at: NSPoint(x: frame.minX, y: cell.pullsDown ? bottom : top), in: view)
        default:
            menu.popUp(positioning: nil, at: pointer, in: nil)
        }
    }

    private static func highlight(_ index: Int, _ impl: NSObject) -> String? {
        let selector = NSSelectorFromString("highlightItemAtIndex:")
        guard impl.responds(to: selector) else { return "missing highlightItemAtIndex:" }
        typealias Fn = @convention(c) (AnyObject, Selector, Int) -> Void
        unsafeBitCast(impl.method(for: selector), to: Fn.self)(impl, selector, index)
        return nil
    }

    private static func send(_ name: String, _ object: NSObject) -> String? {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector) else { return "missing \(name)" }
        typealias Fn = @convention(c) (AnyObject, Selector) -> Void
        unsafeBitCast(object.method(for: selector), to: Fn.self)(object, selector)
        return nil
    }

    // MARK: the proof

    /// Why the menus of this macOS cannot be drawn, or nil when a test menu with a submenu is drawn with none of its
    /// windows on screen.
    static func findProofProblem(over window: NSWindow) -> String? {
        #if DEBUG
            if environment["MACNODE_DEV_MENU_FAULT"] == "hang" { while true { sleep(1) } }
        #endif
        let menu = NSMenu()
        menu.addItem(.sectionHeader(title: "Proof"))
        let checked = menu.addItem(withTitle: "Checked", action: nil, keyEquivalent: "p")
        checked.state = .on
        checked.image = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
        menu.addItem(.separator())
        let opener = menu.addItem(withTitle: "More", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.addItem(withTitle: "Inside", action: nil, keyEquivalent: "")
        opener.submenu = submenu

        let onScreenBefore = countOwnWindowsOnScreen()
        var drawnCount = 0
        var didShowWindow = false
        let problem = present(
            [menu, submenu], path: [menu.index(of: opener), 0], placement: .atPointer,
            pointer: NSPoint(x: window.frame.midX, y: window.frame.midY), appearance: NSApp.effectiveAppearance
        ) { _, popups in
            didShowWindow = countOwnWindowsOnScreen() > onScreenBefore
            drawnCount = popups.count { Renderer.picture(of: $0, scale: 2).map(isDrawn) == true }
        }
        if let problem { return problem }
        if didShowWindow || countOwnWindowsOnScreen() > onScreenBefore { return "a window of the test menu came on screen" }
        return drawnCount == 2 ? nil : "\(drawnCount) of 2 test menu windows were rendered"
    }

    private static func countOwnWindowsOnScreen() -> Int {
        let all = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        return all.count { ($0[kCGWindowOwnerPID as String] as? pid_t) == getpid() }
    }

    /// Whether anything is in the picture: a part of it that is not fully transparent.
    private static func isDrawn(_ image: CGImage) -> Bool {
        guard let data = image.dataProvider?.data as Data? else { return false }
        return stride(from: 3, to: data.count, by: 4).contains { data[$0] != 0 }
    }
}
