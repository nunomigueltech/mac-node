import AppKit
import ObjectiveC

/// Keeps the Mac's real mouse out of a copy. The window server tells a copy's window when the real cursor comes over
/// it or leaves it, also though the window takes no clicks, and AppKit then makes more such events.
@MainActor
enum RealMouse {
    private static let pointerEvents: Set<NSEvent.EventType> = [.mouseMoved, .mouseEntered, .mouseExited, .cursorUpdate]
    private static var virtualMouseMark: UInt8 = 0

    /// From here on the app is sent only those pointer events that are marked as the virtual mouse's. Those that the
    /// harness hands to an owner itself do not pass this way. Every other one passes `NSApplication.sendEvent`, before
    /// the app's event monitors and its windows.
    static func block() {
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

    static func markAsVirtual(_ event: NSEvent) {
        objc_setAssociatedObject(event, &virtualMouseMark, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
}
