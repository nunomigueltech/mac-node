import AppKit
import ObjectiveC
import UICore
import XCDriverCore

/// A pointer that exists only inside this process: AppKit is told where it is, and events are made for it.
/// No event goes to the HID system or to the window server.
@MainActor
enum VirtualMouse {
    /// Where the pointer is until it is first moved: far from every window, and with no cursor.
    nonisolated static let nowhere = NSPoint(x: -30000, y: -30000)
    static var location = nowhere { didSet { Pointer.shared.location = location } }  // screen
    static var hasMoved: Bool { location != nowhere }
    static var eventNumber = 100
    static var installed = false

    /// What the virtual mouse and keyboard hold down, as `NSEvent` then answers for any caller.
    static var isButtonDown = false { didSet { Pointer.shared.buttons = isButtonDown ? 1 : 0 } }
    static var modifiers: NSEvent.ModifierFlags = [] { didSet { Pointer.shared.modifiers = modifiers.rawValue } }

    // MARK: pointer state

    static func swap(_ cls: AnyClass, _ name: String, _ block: Any) {
        guard let method = class_getInstanceMethod(cls, NSSelectorFromString(name)) else { say("missing \(cls) \(name)"); return }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    static func installPointerState() {
        guard !installed else { return }
        installed = true
        let meta: AnyClass = object_getClass(NSEvent.self)!
        swap(meta, "mouseLocation", { (_: AnyObject) -> NSPoint in Pointer.shared.location }
            as @convention(block) (AnyObject) -> NSPoint)
        // Only the virtual mouse's button and keys are ever held, whatever the desktop's user holds down.
        swap(meta, "pressedMouseButtons", { (_: AnyObject) -> Int in Pointer.shared.buttons }
            as @convention(block) (AnyObject) -> Int)
        swap(meta, "modifierFlags", { (_: AnyObject) -> UInt in Pointer.shared.modifiers }
            as @convention(block) (AnyObject) -> UInt)
        swap(NSWindow.self, "mouseLocationOutsideOfEventStream", { (window: NSWindow) -> NSPoint in
            MainActor.assumeIsolated { window.convertPoint(fromScreen: location) }
        } as @convention(block) (NSWindow) -> NSPoint)
        let windowMeta: AnyClass = object_getClass(NSWindow.self)!
        swap(windowMeta, "windowNumberAtPoint:belowWindowWithWindowNumber:", { (_: AnyObject, point: NSPoint, _: Int) -> Int in
            MainActor.assumeIsolated { topWindow(at: point)?.windowNumber ?? 0 }
        } as @convention(block) (AnyObject, NSPoint, Int) -> Int)
    }

    private static var isRealPointerKeptOut = false

    /// The window server tells the app where the Mac's real pointer is, also for a hidden window: a window that opens
    /// under it gets an enter event, SwiftUI takes its own pointer to be inside and calls no hover handler for the
    /// virtual one. AppKit routes to tracking areas only what it received, never what is sent here to an area's owner,
    /// so only events that carry the harness's mark pass. The pointer's place is replaced from the start too, not at the
    /// first move: AppKit reads it when it makes a new window's areas.
    static func keepOutRealPointer() {
        guard !isRealPointerKeptOut else { return }
        isRealPointerKeptOut = true
        installPointerState()
        swizzleTrackingArea()
        let name = "_routeEnterExitEvent:"
        let selector = NSSelectorFromString(name)
        guard let manager: AnyClass = NSClassFromString("_NSTrackingAreaAKManager"),
            Cursor.hasMethod(manager, name, types: "v@:@"),
            let method = class_getInstanceMethod(manager, selector)
        else {
            say("the real pointer may show as hover: _NSTrackingAreaAKManager.\(name) is missing or has other types")
            return
        }
        typealias Fn = @convention(c) (AnyObject, Selector, NSEvent) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        let block: @convention(block) (AnyObject, NSEvent) -> Void = { router, event in
            if objc_getAssociatedObject(event, &areaKey) != nil { original(router, selector, event) }
        }
        if !replaceAndProve(manager, name, block) { say("the real pointer may show as hover: \(name) was not replaced") }
    }

    /// The front window of this app under a screen point: popovers and sheets lie above their parents.
    static func topWindow(at point: NSPoint) -> NSWindow? {
        NSApp.windows.filter { $0.isVisible && $0.frame.contains(point) }
            .max { rank($0) < rank($1) }
    }
    /// Higher is further in front, for clicks and for the picture alike. A window goes with its sheets and popovers:
    /// first by that family's level, then the family with the key window, as in the real app (a copy that is never
    /// on screen has no other order for them), then the sheet or popover above its parent.
    static func rank(_ window: NSWindow) -> (Int, Int, Int, Int) {
        let (root, depth) = root(of: window)
        let holdsKeyWindow = NSApp.keyWindow.map { self.root(of: $0).window === root } ?? false
        return (root.level.rawValue, holdsKeyWindow ? 1 : 0, depth, window.isKeyWindow ? 1 : 0)
    }

    private static func root(of window: NSWindow) -> (window: NSWindow, depth: Int) {
        var root = window, depth = 0
        while let parent = root.parent ?? root.sheetParent, depth < 5 { root = parent; depth += 1 }
        return (root, depth)
    }

    // MARK: event building

    static func event(
        _ type: NSEvent.EventType, _ screen: NSPoint, _ window: NSWindow, clicks: Int = 1, pressure: Float? = nil
    ) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: window.convertPoint(fromScreen: screen), modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: eventNumber, clickCount: clicks,
            pressure: pressure ?? (type == .leftMouseUp || type == .mouseMoved ? 0 : 1))!
    }

    /// A wheel event in points, so that the content has moved when `scrollWheel` returns.
    static func scrollEvent(deltaX: Double, deltaY: Double, _ screen: NSPoint, _ window: NSWindow) throws -> NSEvent {
        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        let local = window.convertPoint(fromScreen: screen)
        func make(at point: NSPoint) -> NSEvent? {
            let wheel = CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(deltaY), wheel2: Int32(deltaX),
                wheel3: 0)
            // Without this the event carries the keys that are held on the desktop.
            wheel?.flags = CGEventFlags(rawValue: UInt64(modifiers.rawValue))
            wheel?.location = CGPoint(x: point.x, y: screenHeight - point.y)
            wheel?.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
            wheel?.setIntegerValueField(
                .mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
            return wheel.flatMap(NSEvent.init(cgEvent:))
        }
        // AppKit cannot always tie the event to the window; its location is then read as a place in the window.
        let event = make(at: screen).flatMap { $0.window == nil ? make(at: local) : $0 }
        guard let event else { throw MacUIError.invalidInput("Cannot make a scroll event") }
        return event
    }

    // MARK: tracking areas

    private static var inside: [(NSTrackingArea, NSView, String)] = []
    static var areaKey: UInt8 = 0
    static var trackingSwizzled = false

    static func swizzleTrackingArea() {
        guard !trackingSwizzled else { return }
        trackingSwizzled = true
        guard let method = class_getInstanceMethod(NSEvent.self, NSSelectorFromString("trackingArea")) else { return }
        typealias Fn = @convention(c) (NSEvent, Selector) -> Unmanaged<AnyObject>?
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        let selector = NSSelectorFromString("trackingArea")
        let block: @convention(block) (NSEvent) -> Unmanaged<AnyObject>? = { event in
            if let area = objc_getAssociatedObject(event, &areaKey) as? NSTrackingArea { return .passUnretained(area) }
            return original(event, selector)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func send(_ name: String, to area: NSTrackingArea, _ event: NSEvent) {
        guard let owner = area.owner as? NSObject else { return }
        let selector = NSSelectorFromString(name)
        guard owner.responds(to: selector) else { return }
        objc_setAssociatedObject(event, &areaKey, area, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        _ = owner.perform(selector, with: event)
    }

    private static func enterExit(_ type: NSEvent.EventType, _ screen: NSPoint, _ window: NSWindow, _ area: NSTrackingArea) -> NSEvent {
        NSEvent.enterExitEvent(
            with: type, location: window.convertPoint(fromScreen: screen), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: eventNumber, trackingNumber: area.hash, userData: nil)!
    }

    private static func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(views) }

    /// The window under the pointer and the tracking areas there.
    static var placesUnderPointer: Set<String> {
        guard hasMoved, let window = topWindow(at: location) else { return [] }
        return Set(inside.map(\.2) + ["window \(window.windowNumber)"])
    }

    /// Held weakly: a new view at the address of one that is gone has not had its areas built.
    private static let updated = NSMapTable<NSView, NSValue>.weakToStrongObjects()

    /// An area that AppKit or SwiftUI replaced is still the same place: same owner, view, rectangle and options.
    private static func key(_ area: NSTrackingArea, _ view: NSView) -> String {
        let owner = (area.owner as AnyObject?).map { "\(Unmanaged.passUnretained($0).toOpaque())" } ?? "-"
        let rect = area.options.contains(.inVisibleRect) ? "visible" : NSStringFromRect(area.rect)
        return "\(owner) \(Unmanaged.passUnretained(view).toOpaque()) \(rect) \(area.options.rawValue)"
    }

    /// Areas are rebuilt once, after layout, and again only when the view's frame changes.
    private static func refreshAreas(of view: NSView) {
        let frame = view.convert(view.bounds, to: nil)
        if updated.object(forKey: view)?.rectValue == frame { return }
        updated.setObject(NSValue(rect: frame), forKey: view)
        view.updateTrackingAreas()
    }

    /// What the window server does for one step of the pointer.
    static func deliverMove(at screen: NSPoint) {
        Cursor.pointerMoved()
        deliver(at: screen)
    }

    /// What changed under a pointer that rests, after a scroll, a new size or a closed window. SwiftUI looks again only
    /// once the pointer is elsewhere than it was, so it moves a point aside and back. SwiftUI asks for some of its
    /// cursors on the run loop's next turns, which the caller gives it.
    static func updateUnderRestingPointer() {
        // While a menu is open, no window under it hears of the pointer.
        guard hasMoved, capturedMenu == nil else { return }
        let rest = location
        for place in [NSPoint(x: rest.x + 1, y: rest.y), rest] {
            location = place
            deliver(at: place)
        }
    }

    /// Exits from the tracking areas the pointer is no longer in, the move event, the cursor that belongs there, then
    /// enter, cursor update and move, by geometry.
    private static func deliver(at screen: NSPoint) {
        swizzleTrackingArea()
        let top = topWindow(at: screen)
        var now: [(NSTrackingArea, NSView, String)] = []
        if let window = top, let root = window.contentView?.superview ?? window.contentView {
            let point = window.convertPoint(fromScreen: screen)
            for view in views(root) where !view.isHiddenOrHasHiddenAncestor {
                refreshAreas(of: view)
                let local = view.convert(point, from: nil)
                for area in view.trackingAreas {
                    if area.options.contains(.activeInKeyWindow) && !window.isKeyWindow { continue }
                    // The visible rectangle of a view that does not clip can reach far beyond its bounds.
                    let visible = view.visibleRect.intersection(view.bounds)
                    let rect = area.options.contains(.inVisibleRect) ? visible : area.rect.intersection(visible)
                    if rect.contains(local) { now.append((area, view, key(area, view))) }
                }
            }
        }
        let before = inside
        // Before the exits, so that what an exit handler asks for counts as asked over what is under the pointer now.
        inside = now
        for (area, view, old) in before where !now.contains(where: { $0.2 == old }) {
            if let window = view.window, area.options.contains(.mouseEnteredAndExited) {
                send("mouseExited:", to: area, enterExit(.mouseExited, screen, window, area))
            }
        }
        if let window = top { NSApp.sendEvent(event(.mouseMoved, screen, window)) }
        Cursor.applyWindowAnswer(in: top, at: screen)
        // Before the areas' own handlers, so that SwiftUI's default does not undo what a view inside it asks for.
        if let window = top { tellHostingView(of: window, at: screen) }
        if let window = top {
            for (area, _, this) in now {
                let entered = !before.contains { $0.2 == this }
                if entered && area.options.contains(.mouseEnteredAndExited) {
                    send("mouseEntered:", to: area, enterExit(.mouseEntered, screen, window, area))
                }
                // As the window server does, a cursor update is only for an area the pointer came into.
                if entered && area.options.contains(.cursorUpdate) {
                    send("cursorUpdate:", to: area, enterExit(.cursorUpdate, screen, window, area))
                }
                if area.options.contains(.mouseMoved) {
                    send("mouseMoved:", to: area, event(.mouseMoved, screen, window))
                }
            }
        }
    }

    /// SwiftUI shows its hover effects, and asks for its cursors, only when the hosting view under the pointer is told
    /// directly: the events made for its tracking area do not reach them.
    private static func tellHostingView(of window: NSWindow, at point: NSPoint) {
        guard let root = window.contentView?.superview else { return }
        var view = root.hitTest(window.convertPoint(fromScreen: point))
        while let here = view, !String(describing: Swift.type(of: here)).contains("HostingView") { view = here.superview }
        view?.mouseMoved(with: event(.mouseMoved, point, window))
    }

    // MARK: moving

    /// Told at once when a dialog opens during a glide, with the request's error: the glide returns only after a later
    /// request has answered the dialog.
    static var onDialogDuringGlide: (MacUIError) -> Void = { _ in }

    /// Glides the pointer to a screen point in a few steps. Throws where a dialog opened meanwhile, so that what the
    /// pointer glided there for is not done.
    static func move(to target: NSPoint) throws {
        let dialogBefore = NSApp.modalWindow
        var interruption: MacUIError?
        let watch = Timer(timeInterval: 0.05, repeats: true) { timer in
            MainActor.assumeIsolated {
                guard let dialog = NSApp.modalWindow, dialog !== dialogBefore else { return }
                let error = makeInterruptionError(by: dialog)
                interruption = error
                timer.invalidate()
                onDialogDuringGlide(error)
            }
        }
        RunLoop.main.add(watch, forMode: .common)
        defer { watch.invalidate() }
        let steps = 4
        installPointerState()
        let start = hasMoved ? location : NSPoint(x: target.x - 12, y: target.y - 12)
        // One step more where it ends: AppKit delivers some enters and exits again, after the move they belong to,
        // and this lets what lies under the pointer have the last word, for its cursor above all.
        for step in 1...steps + 1 {
            let t = CGFloat(min(step, steps)) / CGFloat(steps)
            location = NSPoint(x: start.x + (target.x - start.x) * t, y: start.y + (target.y - start.y) * t)
            eventNumber += 1
            deliverMove(at: location)
            Harness.pump(0.016)
        }
        Harness.pump(0.15)
        if let interruption { throw interruption }
    }

    private static func makeInterruptionError(by dialog: NSWindow) -> MacUIError {
        // An alert's window has no title; its message is the first text in it.
        func texts(_ view: NSView) -> [String] {
            (view as? NSTextField).map { [$0.stringValue] } ?? view.subviews.flatMap(texts)
        }
        let name = dialog.title.isEmpty ? dialog.contentView.map(texts)?.first { !$0.isEmpty } : dialog.title
        let named = name.map { " (\($0.debugDescription))" } ?? ""
        return .invalidInput("A dialog\(named) opened while the pointer moved; nothing was clicked or moved")
    }
}

/// The pointer state as any thread may read it.
final class Pointer: @unchecked Sendable {
    static let shared = Pointer()
    var location = VirtualMouse.nowhere
    var buttons = 0
    var modifiers: UInt = 0
}
