import AppKit
import ObjectiveC

/// Keeps the Mac's real mouse out of a copy. The window server tells a copy's window when the real cursor comes over
/// it or leaves it, also though the window takes no clicks, and AppKit then makes more such events. Both ways in are
/// closed: what is sent to the app, and the enter and exit events that AppKit routes to tracking areas without that.
@MainActor
enum RealMouse {
    private static let pointerEvents: Set<NSEvent.EventType> = [.mouseMoved, .mouseEntered, .mouseExited, .cursorUpdate]
    private static var virtualMouseMark: UInt8 = 0

    static func block() {
        blockSentEvents()
        blockRoutedEnterExitEvents()
    }

    /// From here on the app is sent only those pointer events that are marked as the virtual mouse's, before its event
    /// monitors and its windows hear of them.
    private static func blockSentEvents() {
        let selector = #selector(NSApplication.sendEvent(_:))
        guard let method = class_getInstanceMethod(NSApplication.self, selector) else {
            say("FATAL the real mouse is not blocked")
            _exit(94)
        }
        typealias Fn = @convention(c) (NSApplication, Selector, NSEvent) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        let block: @convention(block) (NSApplication, NSEvent) -> Void = { app, event in
            let isFromRealMouse = MainActor.assumeIsolated {
                pointerEvents.contains(event.type) && objc_getAssociatedObject(event, &virtualMouseMark) == nil
            }
            if !isFromRealMouse { original(app, selector, event) }
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    /// The window server tells the app where the Mac's real pointer is, also for a hidden window: a window that opens
    /// under it gets an enter event, SwiftUI takes its own pointer to be inside and calls no hover handler for the
    /// virtual one. AppKit routes to tracking areas only what it received, never what is sent here to an area's owner,
    /// so only events that carry the harness's mark pass.
    private static func blockRoutedEnterExitEvents() {
        let name = "_routeEnterExitEvent:"
        let selector = NSSelectorFromString(name)
        guard let manager: AnyClass = NSClassFromString("_NSTrackingAreaAKManager"),
            let method = class_getInstanceMethod(manager, selector),
            method_getTypeEncoding(method).map({ String(cString: $0).filter { !$0.isNumber } }) == "v@:@"
        else {
            say("FATAL the real mouse is not blocked: _NSTrackingAreaAKManager.\(name) is missing or has other types")
            _exit(94)
        }
        typealias Fn = @convention(c) (AnyObject, Selector, NSEvent) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        let block: @convention(block) (AnyObject, NSEvent) -> Void = { router, event in
            if objc_getAssociatedObject(event, &VirtualMouse.areaKey) != nil { original(router, selector, event) }
        }
        if !replaceAndProve(manager, name, block) {
            say("FATAL the real mouse is not blocked: \(name) was not replaced")
            _exit(94)
        }
    }

    static func markAsVirtual(_ event: NSEvent) {
        objc_setAssociatedObject(event, &virtualMouseMark, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
}
