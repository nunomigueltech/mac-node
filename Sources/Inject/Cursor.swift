import AppKit
import ObjectiveC

/// The cursor the app asks for, kept in this process, never passed on to macOS, and drawn into the pictures.
///
/// Which cursor belongs under the pointer is what the window there answers for its cursor rects, until the app asks
/// for one. What the app asked for stays until the pointer leaves a place it was asked over, a tracking area or the
/// window, or until the window's answer changes.
///
/// That takes private AppKit methods. Where this macOS lacks one of them, or has it with other types, the app's
/// requests are still kept from macOS, and pictures show no cursor and name none: a wrong shape would mislead more
/// than a missing one.
///
/// A subclass of `NSCursor` is left as it is: what it asks for reaches `NSCursor`'s own methods, which are replaced.
/// One that overrides them and never calls them asks AppKit for nothing.
@MainActor
enum Cursor {
    private(set) static var isAvailable = false
    private static var hasInterceptedRequests = false

    /// Written on the main thread alone, and read under `currentLock`, as `NSCursor.current` is on any thread.
    private nonisolated(unsafe) static var current = NSCursor.arrow
    private nonisolated static let currentLock = NSLock()
    /// What a push covered: the window's own answer, which its pop goes back to and may have changed by then, or a
    /// cursor the app had asked for.
    private enum CoveredCursor {
        case windowAnswer
        case request(NSCursor)
    }

    /// What each push covered, and nil for a push that was not shown, so that its pop changes nothing.
    private static var stack: [CoveredCursor?] = []
    /// AppKit's own cursor over the app's, as at the edge of a window that can be resized.
    private static var appKitOverride: NSCursor?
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
    /// Where the pointer was when the app asked for `current`; empty where `current` is the window's answer.
    private static var requestPlaces: Set<String> = []

    private static let resolveSelector = NSSelectorFromString("_setCursorForMouseLocation:")
    private static let routeSelector = NSSelectorFromString("routeEnterExitEvent:")

    // MARK: requests

    /// The app may ask on any thread; what it asks is taken on the main one, in the order asked.
    private nonisolated static func onMain(_ change: @escaping @MainActor () -> Void) {
        if Thread.isMainThread { return MainActor.assumeIsolated(change) }
        DispatchQueue.main.async { MainActor.assumeIsolated(change) }
    }

    private static let onSet: @convention(block) (NSCursor) -> Void = { cursor in
        onMain {
            if isAskingWindow { windowAnswer = cursor } else if !isEnteringCoveredWindow { take(cursor) }
        }
    }
    private static let onPush: @convention(block) (NSCursor) -> Void = { cursor in
        onMain {
            if isAskingWindow { windowAnswer = cursor; return }
            let covered: CoveredCursor = requestPlaces.isEmpty ? .windowAnswer : .request(current)
            stack.append(isEnteringCoveredWindow ? nil : covered)
            if !isEnteringCoveredWindow { take(cursor) }
        }
    }
    private static let onPop: @convention(block) (AnyObject) -> Void = { _ in
        onMain {
            guard !isAskingWindow, let entry = stack.popLast(), let covered = entry else { return }
            switch covered {
            case .windowAnswer:
                requestPlaces = []
                show(lastAnswer ?? .arrow)
            case .request(let cursor):
                take(cursor)
            }
        }
    }

    /// One method of AppKit's and the block that takes its place.
    private typealias Replacement = (cls: AnyClass, name: String, block: Any)

    static func interceptRequests() {
        guard !hasInterceptedRequests else { return }
        hasInterceptedRequests = true
        // The public requests first, whatever else this macOS has: none may reach the desktop's cursor.
        let meta: AnyClass = object_getClass(NSCursor.self)!
        let isKeptFromMacOS = replaceAll([
            (NSCursor.self, "set", onSet), (NSCursor.self, "push", onPush), (NSCursor.self, "pop", onPop),
            (meta, "pop", onPop),
            (meta, "currentCursor", { (_: AnyObject) -> NSCursor in currentLock.withLock { current } }
                as @convention(block) (AnyObject) -> NSCursor),
            (meta, "hide", { (_: AnyObject) in onMain { hideCount += 1 } } as @convention(block) (AnyObject) -> Void),
            (meta, "unhide", { (_: AnyObject) in onMain { hideCount = max(0, hideCount - 1) } }
                as @convention(block) (AnyObject) -> Void),
            (meta, "hideUntilChanged", { (_: AnyObject) in onMain { isHiddenUntilChange = true } }
                as @convention(block) (AnyObject) -> Void),
            (meta, "setHiddenUntilMouseMoves:", { (_: AnyObject, isHidden: Bool) in
                onMain { isHiddenUntilMove = isHidden }
            } as @convention(block) (AnyObject, Bool) -> Void),
        ])
        interceptHiddenQuery()
        isAvailable = isKeptFromMacOS && interceptResolution()
    }

    /// SwiftUI calls no hover handler for a pointer that comes into a view while `+[NSCursor _isHidden]` is true,
    /// and AppKit's own answer is the window server's, for the whole Mac: typing anywhere hides the real cursor. So
    /// the copy answers for its own cursor alone. Without the method, hover goes unheard at those times and the rest
    /// of the cursor work is not affected.
    static func interceptHiddenQuery() {
        let meta: AnyClass = object_getClass(NSCursor.self)!
        let name = "_isHidden"
        let answer: @convention(block) (AnyObject) -> Bool = { _ in
            Thread.isMainThread && MainActor.assumeIsolated { isHiddenByApp }
        }
        if !hasMethod(meta, name, types: "B@:") || !replaceAndProve(meta, name, answer) {
            say("hover may go unheard: NSCursor.\(name) is missing, has other types or was not replaced")
        }
    }

    /// Replaces what AppKit itself does with cursors, and says whether all of it is as this code knows it.
    private static func interceptResolution() -> Bool {
        guard let manager: AnyClass = NSClassFromString("_NSTrackingAreaAKManager") else {
            say("cursor off: this macOS has no _NSTrackingAreaAKManager")
            return false
        }
        let meta: AnyClass = object_getClass(NSCursor.self)!
        let methods: [(cls: AnyClass, name: String, types: String)] = [
            (meta, "_clearOverrideCursorAndSetArrow", "v@:"), (meta, "_setOverrideCursor:type:", "v@:@q"),
            (NSWindow.self, "_shouldShowCursorRects", "B@:"), (NSWindow.self, "_shouldResetCursorRects", "B@:"),
            (NSWindow.self, "\(resolveSelector)", "v@:{CGPoint=dd}"),
            (manager, "cursorUpdate:", "v@:@"), (manager, "\(routeSelector)", "B@:@"),
        ]
        let unknown = methods.filter { !hasMethod($0.cls, $0.name, types: $0.types) }.map { "\($0.cls).\($0.name)" }
        guard unknown.isEmpty else {
            say("cursor off: this macOS lacks, or has with other types: \(unknown.joined(separator: ", "))")
            return false
        }
        return replaceAll([
            // AppKit's own reset while it routes a move, from what it believes the window server shows. Nobody asked.
            (meta, "_clearOverrideCursorAndSetArrow", { (_: AnyObject) in } as @convention(block) (AnyObject) -> Void),
            (meta, "_setOverrideCursor:type:", { (_: AnyObject, cursor: NSCursor?, _: Int) in
                onMain {
                    if cursor !== appKitOverride { isHiddenUntilChange = false }
                    appKitOverride = cursor
                }
            } as @convention(block) (AnyObject, NSCursor?, Int) -> Void),
            // A window of an app that is not active resolves no cursor by itself.
            (NSWindow.self, "_shouldShowCursorRects", { (_: AnyObject) -> Bool in true }
                as @convention(block) (AnyObject) -> Bool),
            (NSWindow.self, "_shouldResetCursorRects", { (_: AnyObject) -> Bool in true }
                as @convention(block) (AnyObject) -> Bool),
            // AppKit's arrow at the end of the responder chain, for a cursor update that no view handled.
            (manager, "cursorUpdate:", { (_: AnyObject, _: NSEvent) in }
                as @convention(block) (AnyObject, NSEvent) -> Void),
            (manager, "\(routeSelector)", makeEnterExitRoute(of: manager)),
        ])
    }

    private static func replaceAll(_ replacements: [Replacement]) -> Bool {
        let unreplaced = replacements.filter { !replaceAndProve($0.cls, $0.name, $0.block) }
        if unreplaced.isEmpty { return true }
        say("cursor off: not replaced: \(unreplaced.map { "\($0.cls).\($0.name)" }.joined(separator: ", "))")
        return false
    }

    /// Whether the class has the method with these types, written as `method_getTypeEncoding` does, without offsets.
    static func hasMethod(_ cls: AnyClass, _ name: String, types: String) -> Bool {
        guard let method = class_getInstanceMethod(cls, NSSelectorFromString(name)),
            let encoding = method_getTypeEncoding(method)
        else { return false }
        return String(cString: encoding).filter { !$0.isNumber } == types
    }

    /// AppKit's own routing, with note taken of an enter event for a window that is not under the pointer.
    private static func makeEnterExitRoute(of manager: AnyClass) -> Any {
        typealias Fn = @convention(c) (AnyObject, Selector, NSEvent) -> Bool
        let method = class_getInstanceMethod(manager, routeSelector)!
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        let block: @convention(block) (AnyObject, NSEvent) -> Bool = { router, event in
            MainActor.assumeIsolated {
                let wasEnteringCoveredWindow = isEnteringCoveredWindow
                isEnteringCoveredWindow = event.type == .mouseEntered
                    && event.window !== VirtualMouse.topWindow(at: VirtualMouse.location)
                defer { isEnteringCoveredWindow = wasEnteringCoveredWindow }
                return original(router, routeSelector, event)
            }
        }
        return block
    }

    // MARK: the pointer

    static func pointerMoved() {
        isHiddenUntilMove = false
    }

    /// The window's answer is applied only when it changes, or when the pointer has left a place where the app asked
    /// for the cursor it shows. It is applied before the tracking areas hear of the pointer, so that whatever the app
    /// asks for while it handles them wins.
    static func applyWindowAnswer(in window: NSWindow?, at screen: NSPoint) {
        guard isAvailable else { return }
        let answer = window.map { askCursor(of: $0, at: screen) } ?? .arrow
        let isUnchanged = lastAnswer.map { looksSame(answer, $0) } ?? false
        guard !isUnchanged || !requestPlaces.isSubset(of: VirtualMouse.placesUnderPointer) else { return }
        lastAnswer = answer
        requestPlaces = []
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

    /// A view may make a new cursor each time it is asked: the same image and hot spot are then the same answer.
    private static func looksSame(_ cursor: NSCursor, _ other: NSCursor) -> Bool {
        if cursor === other { return true }
        let size = cursor.image.size
        guard cursor.hotSpot == other.hotSpot, size == other.image.size, isDrawable(size) else { return false }
        return cursor.image === other.image || cursor.image.tiffRepresentation == other.image.tiffRepresentation
    }

    private static func take(_ cursor: NSCursor) {
        requestPlaces = VirtualMouse.placesUnderPointer
        show(cursor)
    }

    private static func show(_ cursor: NSCursor) {
        // Asking again for the cursor that is there does not bring back one that is hidden until it changes.
        if cursor !== current { isHiddenUntilChange = false }
        currentLock.withLock { current = cursor }
    }

    // MARK: what a picture shows

    private static var isHiddenByApp: Bool { hideCount > 0 || isHiddenUntilChange || isHiddenUntilMove }

    /// What a picture shows: nil where no cursor is known, which is before the first pointer move, with the pointer
    /// outside every window, where this macOS lacks a method and for an image that cannot be drawn; else the cursor,
    /// or no cursor at all while it is hidden.
    private static var visible: (cursor: NSCursor?, name: String)? {
        guard isAvailable, VirtualMouse.hasMoved, VirtualMouse.topWindow(at: VirtualMouse.location) != nil else {
            return nil
        }
        // While a menu is open, macOS shows the arrow wherever the pointer is.
        if capturedMenu != nil { return (.arrow, "arrow") }
        guard !isHiddenByApp else { return (nil, "hidden") }
        let shown = appKitOverride ?? current
        guard isDrawable(shown.image.size) else { return nil }
        return (shown, name(of: shown))
    }

    /// Larger than any cursor macOS shows; a size beyond it, or not finite, is not drawn.
    private static let largestImageSide: CGFloat = 512

    private static func isDrawable(_ size: NSSize) -> Bool {
        size.width > 0 && size.width <= largestImageSide && size.height > 0 && size.height <= largestImageSide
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
        // The image draws itself with the app's code.
        if let failure = caught({ cursor.image.draw(in: NSRect(origin: origin, size: size)) }) {
            say("cursor not drawn: \(failure)")
        }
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
