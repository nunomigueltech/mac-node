import AppKit
import MachO
import ObjectiveC

/// The cursor the app asks for, kept in this process, never passed on to macOS, and drawn into the pictures.
///
/// It takes private AppKit methods. Where this macOS lacks one of them, nothing is replaced, and pictures show no
/// cursor and name none: a wrong shape would mislead more than a missing one.
@MainActor
enum Cursor {
    private(set) static var isAvailable = false

    private static var current = NSCursor.arrow
    private static var stack: [NSCursor] = []
    /// AppKit's own cursor over the app's, as at the edge of a window that can be resized.
    private static var override: NSCursor?
    private static var hideCount = 0
    private static var isHiddenUntilChange = false
    private static var isHiddenUntilMove = false
    /// Set while AppKit is asked which cursor belongs under the pointer: its `set` is then the answer, not a request.
    private static var isAskingWindow = false
    private static var windowAnswer: NSCursor?
    /// Set while AppKit tells an area of a covered window that the pointer came in, which the window server never
    /// does: what that area then sets, as a text view under a popover does, is not taken.
    private static var isEnteringCoveredWindow = false
    private static var lastAnswer: NSCursor?
    private static var lastAreas: Set<String> = []
    private static var scannedImageCount: UInt32 = 0
    private static var interceptedSubclasses: Set<ObjectIdentifier> = []

    private static let resolveSelector = NSSelectorFromString("_setCursorForMouseLocation:")
    private static let routeSelector = NSSelectorFromString("routeEnterExitEvent:")

    // MARK: requests

    private static let onSet: @convention(block) (NSCursor) -> Void = { cursor in
        MainActor.assumeIsolated {
            if isAskingWindow { windowAnswer = cursor } else if !isEnteringCoveredWindow { show(cursor) }
        }
    }
    private static let onPush: @convention(block) (NSCursor) -> Void = { cursor in
        MainActor.assumeIsolated {
            if isAskingWindow { windowAnswer = cursor; return }
            stack.append(current)
            show(cursor)
        }
    }
    private static let onPop: @convention(block) (AnyObject) -> Void = { _ in
        MainActor.assumeIsolated {
            guard !isAskingWindow, let previous = stack.popLast() else { return }
            show(previous)
        }
    }

    static func interceptRequests() {
        guard !isAvailable else { return }
        let meta: AnyClass = object_getClass(NSCursor.self)!
        var replacements: [(AnyClass, String, Any)] = [
            (NSCursor.self, "set", onSet), (NSCursor.self, "push", onPush), (NSCursor.self, "pop", onPop),
            (meta, "pop", onPop),
            // AppKit's own reset while it routes a move, from what it believes the window server shows. Nobody asked.
            (meta, "_clearOverrideCursorAndSetArrow", { (_: AnyObject) in } as @convention(block) (AnyObject) -> Void),
            (meta, "currentCursor", { (_: AnyObject) -> NSCursor in
                nonisolated(unsafe) var asked = NSCursor.arrow
                MainActor.assumeIsolated { asked = current }
                return asked
            } as @convention(block) (AnyObject) -> NSCursor),
            (meta, "_setOverrideCursor:type:", { (_: AnyObject, cursor: NSCursor?, _: Int) in
                MainActor.assumeIsolated {
                    if cursor !== override { isHiddenUntilChange = false }
                    override = cursor
                }
            } as @convention(block) (AnyObject, NSCursor?, Int) -> Void),
            (meta, "hide", { (_: AnyObject) in MainActor.assumeIsolated { hideCount += 1 } }
                as @convention(block) (AnyObject) -> Void),
            (meta, "unhide", { (_: AnyObject) in MainActor.assumeIsolated { hideCount = max(0, hideCount - 1) } }
                as @convention(block) (AnyObject) -> Void),
            (meta, "hideUntilChanged", { (_: AnyObject) in MainActor.assumeIsolated { isHiddenUntilChange = true } }
                as @convention(block) (AnyObject) -> Void),
            (meta, "setHiddenUntilMouseMoves:", { (_: AnyObject, isHidden: Bool) in
                MainActor.assumeIsolated { isHiddenUntilMove = isHidden }
            } as @convention(block) (AnyObject, Bool) -> Void),
            // A window of an app that is not active resolves no cursor by itself.
            (NSWindow.self, "_shouldShowCursorRects", { (_: AnyObject) -> Bool in true }
                as @convention(block) (AnyObject) -> Bool),
            (NSWindow.self, "_shouldResetCursorRects", { (_: AnyObject) -> Bool in true }
                as @convention(block) (AnyObject) -> Bool),
        ]
        // AppKit's arrow at the end of the responder chain, for a cursor update that no view handled.
        let manager: AnyClass? = NSClassFromString("_NSTrackingAreaAKManager")
        if let manager {
            replacements.append((manager, "cursorUpdate:", { (_: AnyObject, _: NSEvent) in }
                as @convention(block) (AnyObject, NSEvent) -> Void))
        }

        var missing = replacements.filter { class_getInstanceMethod($0.0, NSSelectorFromString($0.1)) == nil }
            .map { "\($0.0).\($0.1)" }
        if let manager, class_getInstanceMethod(manager, routeSelector) == nil {
            missing.append("\(manager).\(routeSelector)")
        }
        if manager == nil { missing.append("_NSTrackingAreaAKManager") }
        if !NSWindow.instancesRespond(to: resolveSelector) { missing.append("NSWindow.\(resolveSelector)") }
        guard missing.isEmpty else { return say("cursor off: this macOS has no \(missing.joined(separator: ", "))") }
        if let manager { replacements.append((manager, "\(routeSelector)", makeEnterExitRoute(of: manager))) }
        let unreplaced = replacements.filter { !replaceAndProve($0.0, $0.1, $0.2) }.map { "\($0.0).\($0.1)" }
        guard unreplaced.isEmpty else { return say("cursor off: not replaced: \(unreplaced.joined(separator: ", "))") }
        isAvailable = true
        interceptLoadedSubclasses()
    }

    /// AppKit's own routing, with note taken of an enter event for a window that is not under the pointer.
    private static func makeEnterExitRoute(of manager: AnyClass) -> Any {
        typealias Fn = @convention(c) (AnyObject, Selector, NSEvent) -> Void
        let method = class_getInstanceMethod(manager, routeSelector)!
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        let block: @convention(block) (AnyObject, NSEvent) -> Void = { router, event in
            MainActor.assumeIsolated {
                let wasEnteringCoveredWindow = isEnteringCoveredWindow
                isEnteringCoveredWindow = event.type == .mouseEntered
                    && event.window !== VirtualMouse.topWindow(at: VirtualMouse.location)
                defer { isEnteringCoveredWindow = wasEnteringCoveredWindow }
                original(router, routeSelector, event)
            }
        }
        return block
    }

    /// A framework may bring cursor classes of its own, also one loaded long after the start.
    static func interceptLoadedSubclasses() {
        let imageCount = _dyld_image_count()
        guard isAvailable, imageCount != scannedImageCount else { return }
        scannedImageCount = imageCount
        for cls in findClasses(inheritingFrom: NSCursor.self) where cls != NSCursor.self {
            intercept(subclass: cls)
        }
    }

    /// Replaces the request methods that the class has of its own; the others are NSCursor's, replaced already.
    private static func intercept(subclass cls: AnyClass) {
        guard interceptedSubclasses.insert(ObjectIdentifier(cls)).inserted else { return }
        var count: UInt32 = 0
        guard let list = class_copyMethodList(cls, &count) else { return }
        defer { free(list) }
        let own = Set((0..<Int(count)).map { NSStringFromSelector(method_getName(list[$0])) })
        for (name, block) in [("set", onSet as Any), ("push", onPush as Any), ("pop", onPop as Any)]
        where own.contains(name) {
            replace(cls, name, block)
            say("cursor \(name) of \(NSStringFromClass(cls)) intercepted")
        }
    }

    // MARK: the pointer

    static func pointerMoved() {
        interceptLoadedSubclasses()
        isHiddenUntilMove = false
    }

    /// What the window says belongs under the pointer is applied only when that answer, or the set of tracking areas
    /// under the pointer, changes. It is applied before the tracking areas hear of the move, so that whatever the app
    /// asks for while it handles the move wins.
    static func applyWindowAnswer(in window: NSWindow?, at screen: NSPoint, areasUnderPointer: Set<String>) {
        guard isAvailable else { return }
        let answer = window.map { askCursor(of: $0, at: screen) } ?? .arrow
        guard answer !== lastAnswer || areasUnderPointer != lastAreas else { return }
        lastAnswer = answer
        lastAreas = areasUnderPointer
        show(answer)
    }

    private static func askCursor(of window: NSWindow, at screen: NSPoint) -> NSCursor {
        isAskingWindow = true
        defer { isAskingWindow = false }
        windowAnswer = nil
        window.resetCursorRects()
        typealias Fn = @convention(c) (NSWindow, Selector, NSPoint) -> Void
        unsafeBitCast(window.method(for: resolveSelector), to: Fn.self)(
            window, resolveSelector, window.convertPoint(fromScreen: screen))
        return windowAnswer ?? .arrow
    }

    private static func show(_ cursor: NSCursor) {
        // Asking again for the cursor that is there does not bring back one that is hidden until it changes.
        if cursor !== current { isHiddenUntilChange = false }
        current = cursor
    }

    // MARK: what a picture shows

    /// What a picture shows: nil where no cursor is known, before the first pointer move and where this macOS lacks
    /// a method; else the cursor, or no cursor at all while it is hidden.
    private static var visible: (cursor: NSCursor?, name: String)? {
        guard isAvailable, VirtualMouse.hasMoved else { return nil }
        // While a menu is open, macOS shows the arrow wherever the pointer is.
        if capturedMenu != nil { return (.arrow, "arrow") }
        guard hideCount == 0, !isHiddenUntilChange, !isHiddenUntilMove else { return (nil, "hidden") }
        let shown = override ?? current
        return (shown, name(of: shown))
    }

    static var shapeName: String? { visible?.name }

    /// Draws into the picture, whose origin is the bottom left corner of `canvas`. The hot spot counts from the
    /// image's top left corner.
    static func draw(on canvas: NSRect) {
        guard let cursor = visible?.cursor else { return }
        let pointer = VirtualMouse.location
        let size = cursor.image.size
        let origin = NSPoint(
            x: pointer.x - canvas.minX - cursor.hotSpot.x, y: pointer.y - canvas.minY - (size.height - cursor.hotSpot.y))
        cursor.image.draw(in: NSRect(origin: origin, size: size))
    }

    // MARK: names

    /// NSCursor names none of its cursors, so the standard ones are listed here; any other is "custom". macOS gives
    /// one object for two of them, such as `columnResize` and `resizeLeftRight`: the newer name is first and wins.
    private static var standardCursors: [(String, NSCursor)] {
        [
            ("arrow", .arrow), ("iBeam", .iBeam), ("iBeamVertical", .iBeamCursorForVerticalLayout),
            ("pointingHand", .pointingHand), ("openHand", .openHand), ("closedHand", .closedHand),
            ("crosshair", .crosshair), ("columnResize", .columnResize), ("rowResize", .rowResize),
            ("resizeLeft", .resizeLeft), ("resizeRight", .resizeRight), ("resizeLeftRight", .resizeLeftRight),
            ("resizeUp", .resizeUp), ("resizeDown", .resizeDown), ("resizeUpDown", .resizeUpDown),
            ("disappearingItem", .disappearingItem), ("operationNotAllowed", .operationNotAllowed),
            ("dragLink", .dragLink), ("dragCopy", .dragCopy), ("contextualMenu", .contextualMenu),
            ("zoomIn", .zoomIn), ("zoomOut", .zoomOut),
        ]
    }

    static func name(of cursor: NSCursor) -> String {
        standardCursors.first { $0.1 === cursor }?.0 ?? "custom"
    }
}
