import AppKit
import ObjectiveC

/// A pointer that exists only inside this process: AppKit is told where it is, and events are made for it.
/// No event goes to the HID system or to the window server.
@MainActor
enum VirtualMouse {
    static var location = NSPoint(x: -30000, y: -30000) { didSet { Pointer.shared.location = location } }  // screen
    static var buttons = 0 { didSet { Pointer.shared.buttons = buttons } }
    static var modifiers: NSEvent.ModifierFlags = [] { didSet { Pointer.shared.modifiers = modifiers.rawValue } }
    static var eventNumber = 100
    static var installed = false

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

    /// The front window of this app under a screen point: popovers and sheets lie above their parents.
    static func topWindow(at point: NSPoint) -> NSWindow? {
        NSApp.windows.filter { $0.isVisible && $0.frame.contains(point) }
            .max { rank($0) < rank($1) }
    }
    static func rank(_ window: NSWindow) -> Int {
        var depth = 0
        var parent = window.parent ?? window.sheetParent
        while let p = parent, depth < 5 { depth += 1; parent = p.parent ?? p.sheetParent }
        return depth * 1000 + window.level.rawValue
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
            with: type, location: window.convertPoint(fromScreen: screen), modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: eventNumber, trackingNumber: area.hash, userData: nil)!
    }

    private static func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(views) }

    private static var updated: [ObjectIdentifier: NSRect] = [:]

    /// An area that AppKit or SwiftUI replaced is still the same place: same owner, view, rectangle and options.
    private static func key(_ area: NSTrackingArea, _ view: NSView) -> String {
        let owner = (area.owner as AnyObject?).map { "\(Unmanaged.passUnretained($0).toOpaque())" } ?? "-"
        let rect = area.options.contains(.inVisibleRect) ? "visible" : NSStringFromRect(area.rect)
        return "\(owner) \(Unmanaged.passUnretained(view).toOpaque()) \(rect) \(area.options.rawValue)"
    }

    /// Areas are rebuilt once, after layout, and again only when the view's frame changes.
    private static func refreshAreas(of view: NSView) {
        let frame = view.convert(view.bounds, to: nil)
        if updated[ObjectIdentifier(view)] == frame { return }
        updated[ObjectIdentifier(view)] = frame
        view.updateTrackingAreas()
    }

    /// What the window server does for tracking areas: enter, move, cursor update and exit, by geometry.
    static func deliverTracking(at screen: NSPoint) {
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
                    let rect = area.options.contains(.inVisibleRect) ? view.visibleRect : area.rect.intersection(view.visibleRect)
                    if rect.contains(local) { now.append((area, view, key(area, view))) }
                }
            }
        }
        for (area, view, old) in inside where !now.contains(where: { $0.2 == old }) {
            if let window = view.window, area.options.contains(.mouseEnteredAndExited) {
                send("mouseExited:", to: area, enterExit(.mouseExited, screen, window, area))
            }
        }
        if let window = top {
            for (area, _, this) in now {
                let entered = !inside.contains { $0.2 == this }
                if entered && area.options.contains(.mouseEnteredAndExited) {
                    send("mouseEntered:", to: area, enterExit(.mouseEntered, screen, window, area))
                }
                if area.options.contains(.mouseMoved) {
                    send("mouseMoved:", to: area, event(.mouseMoved, screen, window))
                }
                if area.options.contains(.cursorUpdate) {
                    send("cursorUpdate:", to: area, enterExit(.cursorUpdate, screen, window, area))
                }
            }
        }
        inside = now
    }

    // MARK: moving

    /// Glides the pointer to a screen point in a few steps.
    static func move(to target: NSPoint, steps: Int = 4) {
        installPointerState()
        let start = location.x < -20000 ? NSPoint(x: target.x - 12, y: target.y - 12) : location
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            location = NSPoint(x: start.x + (target.x - start.x) * t, y: start.y + (target.y - start.y) * t)
            eventNumber += 1
            if let window = topWindow(at: location) { NSApp.sendEvent(event(.mouseMoved, location, window)) }
            deliverTracking(at: location)
            Harness.pump(0.016)
        }
        Harness.pump(0.15)
    }
}

/// The pointer state as any thread may read it.
final class Pointer: @unchecked Sendable {
    static let shared = Pointer()
    var location = NSPoint(x: -30000, y: -30000)
    var buttons = 0
    var modifiers: UInt = 0
}
