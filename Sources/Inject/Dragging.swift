import AppKit
import ObjectiveC
import UICore
import UniformTypeIdentifiers
import XCDriverCore

/// A drag with the virtual mouse. Where the app answers it with a system drag, which never starts, the drop
/// is delivered to the view under the end point inside the process.
extension Commands {
    private static let dragSteps = 12
    private static let dragStepSeconds: TimeInterval = 0.03
    private static let pressBeforeDragSeconds: TimeInterval = 0.15

    /// A real pointer would press or let go on the desktop there, so the app would get nothing.
    private static func makeOutsideError(_ verb: String, at point: NSPoint) -> MacUIError {
        let canvas = Picture.canvas
        return .invalidInput("No window at that point: the drag \(verb) at x \(Int(point.x - canvas.minX)), "
            + "y \(Int(canvas.maxY - point.y)), outside the app's windows; scroll or resize until both ends are in view")
    }

    static func drag(_ drag: DriverDrag, _ done: @escaping (Error?) -> Void) throws {
        flushViews()
        let originsBefore = scrollOrigins(of: allScrollViews)
        var from = try dragPoint(of: drag.from)
        var to = try dragPoint(of: drag.to)
        // Scrolling one end into view moves what was found for the other, or what lies under its point.
        // An end that was scrolled away is not found at all without a reveal.
        let isEachEndInPlace = (try? dragPoint(of: drag.from, reveals: false)) == from
            && (try? dragPoint(of: drag.to, reveals: false)) == to
        let isAnyEndAPoint = [drag.from, drag.to].contains { if case .windowPoint = $0 { true } else { false } }
        guard isEachEndInPlace, !isAnyEndAPoint || scrollOrigins(of: allScrollViews) == originsBefore else {
            throw MacUIError.invalidInput("Scrolling one end of the drag into view moved the other; nothing was dragged. "
                + "Bring both ends into view, then drag again")
        }
        guard let window = VirtualMouse.topWindow(at: from) else { throw makeOutsideError("starts", at: from) }
        try checkIsNotBehindModalDialog(window)
        // AppKit resizes from the edge itself, so a resize that starts just inside it is moved out, both ends alike.
        let resizeStart = findResizeStart(of: window, near: from)
        if let resizeStart {
            to = NSPoint(x: to.x + resizeStart.x - from.x, y: to.y + resizeStart.y - from.y)
            from = resizeStart
        }
        let isResize = resizeStart != nil
        // A resize may end outside the window.
        guard isResize || !isOnResizeEdge(from, of: window) else {
            throw MacUIError.invalidInput(
                "A drag from this window edge would resize the window in a way a live app cannot")
        }
        if let hit = window.accessibilityHitTest(from) as? NSObject { try checkIsEnabled(hit) }
        capturedMenu = nil
        makeKey(window)
        try VirtualMouse.move(to: from)
        VirtualMouse.modifiers = flags(of: drag.modifiers)
        let mouseDown = VirtualMouse.event(.leftMouseDown, from, window)
        // The window to move: the pressed one, or the one the app asks for later (see `refusedDragStart`).
        windowToDrag = try !isResize && startsWindowDrag(window, on: mouseDown) ? window : nil
        // The pointer may end outside the window only where the window's own edge or place follows it.
        guard let endWindow = isResize || windowToDrag != nil ? window : VirtualMouse.topWindow(at: to) else {
            throw makeOutsideError("ends", at: to)
        }
        try checkIsNotBehindModalDialog(endWindow)
        startedDrag = nil
        let blockedBefore = blockedDragStarts
        var movedWindow: ServerWindowDrag?

        func place(_ point: NSPoint, isButtonDown: Bool) {
            VirtualMouse.location = point
            VirtualMouse.isButtonDown = isButtonDown
            lastPoint = point
        }
        func post(_ type: NSEvent.EventType, _ point: NSPoint) {
            place(point, isButtonDown: type != .leftMouseUp)
            server.post(VirtualMouse.event(type, point, window))
        }
        func release(at point: NSPoint, _ error: Error?) {
            post(.leftMouseUp, point)
            // Once the app has had the mouse up, the pointer rests where it was let go: the cursor becomes what
            // belongs there, as the window server would have it.
            server.after(dragStepSeconds) {
                VirtualMouse.deliverMove(at: point)
                done(error)
            }
        }
        func move(step: Int) {
            if movedWindow == nil, let asked = windowToDrag, !isInImitatedFullScreen(asked) {
                movedWindow = ServerWindowDrag(of: asked, pointerDownAt: from)
            }
            // Once the window server drags a window, the app gets no more of the drag's moves.
            if let movedWindow, step <= dragSteps {
                let over = point(between: from, and: to, step: step)
                place(over, isButtonDown: true)
                movedWindow.follow(over)
                return server.after(dragStepSeconds) { move(step: step + 1) }
            }
            if let started = startedDrag {
                return deliverDrop(of: started, from: from, to: to, in: endWindow, drag) {
                    release(at: to, $0)
                }
            }
            guard blockedDragStarts == blockedBefore else {
                return release(at: from, MacUIError.invalidInput(
                    "The app answered this drag with a system drag that a live app cannot imitate; nothing was dropped"))
            }
            guard step <= dragSteps else {
                // A system drag can also start on the last step or while the pointer rests: look again after the rest.
                guard step == dragSteps + 1 else { return release(at: to, nil) }
                return server.after(drag.holdSeconds) { move(step: step + 1) }
            }
            post(.leftMouseDragged, point(between: from, and: to, step: step))
            server.after(dragStepSeconds) { move(step: step + 1) }
        }
        place(from, isButtonDown: true)
        server.post(mouseDown)
        server.after(pressBeforeDragSeconds) { move(step: 1) }
    }

    private static func dragPoint(of end: DragEndpoint, reveals: Bool = true) throws -> NSPoint {
        switch end {
        case .elementIdentifier(let identifier): return try hoverPoint(.identifier(identifier), reveals: reveals)
        case .elementLabel(let label): return try hoverPoint(.label(label), reveals: reveals)
        case .windowPoint(let point): return screenPoint(of: point)
        }
    }

    private static func point(between from: NSPoint, and to: NSPoint, step: Int) -> NSPoint {
        let part = CGFloat(step) / CGFloat(dragSteps)
        return NSPoint(x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part)
    }

    private static var allScrollViews: [NSScrollView] {
        func scrollViews(in view: NSView) -> [NSScrollView] {
            ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
        }
        return server.visible.compactMap(\.contentView).flatMap(scrollViews)
    }

    private static let resizeEdgeWidth: CGFloat = 4

    /// Where AppKit itself would resize the window from for a press at `point`: there, or on the edges that the
    /// point is just inside of, as the window server takes such a press. Its resize then follows the harness's own
    /// events, so the minimum size and live resize apply; no drag reaches the window server.
    private static func findResizeStart(of window: NSWindow, near point: NSPoint) -> NSPoint? {
        let selector = NSSelectorFromString("_resizeDirectionForMouseLocation:")
        guard window.styleMask.contains(.resizable), !isInImitatedFullScreen(window),
            let method = class_getInstanceMethod(type(of: window), selector)
        else { return nil }
        typealias Fn = @convention(c) (AnyObject, Selector, NSPoint) -> Int
        let resizeDirection = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        let noDirection = -1
        let onEdges = Frame(window.frame).pullingToEdges(Point(x: point.x, y: point.y), within: resizeEdgeWidth)
        return [point, NSPoint(x: onEdges.x, y: onEdges.y)].first {
            resizeDirection(window, selector, window.convertPoint(fromScreen: $0)) != noDirection
        }
    }

    private static func isOnResizeEdge(_ point: NSPoint, of window: NSWindow) -> Bool {
        window.styleMask.contains(.resizable) && !isInImitatedFullScreen(window)
            && !window.frame.insetBy(dx: resizeEdgeWidth, dy: resizeEdgeWidth).contains(point)
    }

    /// Whether this press drags the window. The window server takes a press on the bare title bar without asking
    /// the app; for every other press, by a draggable background or a top bar of the content, AppKit's own answer
    /// decides.
    private static func startsWindowDrag(_ window: NSWindow, on mouseDown: NSEvent) throws -> Bool {
        let selector = NSSelectorFromString("_shouldStartWindowDragForEvent:")
        guard window.isMovable, !isInImitatedFullScreen(window) else { return false }
        let inWindow = mouseDown.locationInWindow
        let isOnBareTitleBar = inWindow.y > window.contentLayoutRect.maxY
            && window.contentView?.superview?.hitTest(inWindow)?.mouseDownCanMoveWindow == true
        if isOnBareTitleBar { return true }
        // Guessing "no" would let a test that expects the window to stay pass on a macOS without this question.
        guard let method = class_getInstanceMethod(type(of: window), selector) else {
            throw MacUIError.invalidInput("A live app cannot tell on this macOS whether this drag moves the window")
        }
        typealias Fn = @convention(c) (AnyObject, Selector, NSEvent) -> Bool
        return unsafeBitCast(method_getImplementation(method), to: Fn.self)(window, selector, mouseDown)
    }

    // MARK: the drop

    /// What AppKit does between the start of a drag and its end, for the views of this app.
    private static func deliverDrop(
        of started: StartedDrag, from: NSPoint, to: NSPoint, in window: NSWindow, _ drag: DriverDrag,
        _ done: @escaping (Error?) -> Void
    ) {
        // The copy's own drag pasteboard, never the system's.
        let pasteboard = NSPasteboard(name: .drag)
        pasteboard.clearContents()
        pasteboard.writeObjects(started.items.compactMap { $0.item as? NSPasteboardWriting })
        let source = started.source as? NSDraggingSource
        source?.draggingSession?(started.session, willBeginAt: from)
        let offered = source?.draggingSession(started.session, sourceOperationMaskFor: .withinApplication) ?? .every
        let ignoresModifierKeys = source?.ignoreModifierKeys?(for: started.session) == true
        let askedByKeys = ignoresModifierKeys ? [] : operations(askedBy: drag.modifiers)
        let mask = askedByKeys.isEmpty ? offered : offered.intersection(askedByKeys)
        let info = VirtualDrag(pasteboard: pasteboard, window: window, source: started.source, mask: mask)
        var destination: NSView?
        var operation: NSDragOperation = []

        /// The app's own drop, which may open a modal dialog.
        func performDrop() -> Error? {
            let refusal = MacUIError.invalidInput("Nothing at the end point accepts this drag; nothing was dropped")
            var error: Error? = refusal
            if let destination, !operation.isEmpty {
                if destination.prepareForDragOperation(info), destination.performDragOperation(info) {
                    destination.concludeDragOperation(info)
                    // Optional, and a table view has none.
                    if destination.responds(to: #selector(NSDraggingDestination.draggingEnded(_:))) {
                        destination.draggingEnded(info)
                    }
                    error = nil
                } else {
                    destination.draggingExited(info)
                }
            }
            source?.draggingSession?(started.session, endedAt: to, operation: error == nil ? operation : [])
            return error
        }
        func moveOver(step: Int) {
            let over = point(between: from, and: to, step: step)
            VirtualMouse.location = over
            info.draggingLocation = window.convertPoint(fromScreen: over)
            var next: NSView?
            operation = []
            // Asked from the innermost view out until one takes the drag, as AppKit does.
            for view in destinations(at: info.draggingLocation, in: window, for: pasteboard) {
                let wanted = view === destination ? view.draggingUpdated(info) : view.draggingEntered(info)
                // Only keys that narrow the offer limit the answer: SwiftUI's `.onDrag` offers a copy alone and its
                // targets answer with a move, which the real app carries out. Option does not narrow that offer.
                operation = mask == offered ? wanted : wanted.intersection(mask)
                if !operation.isEmpty {
                    next = view
                    break
                }
                if view !== destination { view.draggingExited(info) }
            }
            if destination !== next { destination?.draggingExited(info) }
            destination = next
            guard step < dragSteps else {
                return server.after(drag.holdSeconds) { runUntilReturnOrNestedLoop(performDrop, done) }
            }
            server.after(dragStepSeconds) { moveOver(step: step + 1) }
        }
        moveOver(step: 1)
    }

    /// What the keys held during a drag ask for, as AppKit reads them.
    private static func operations(askedBy modifiers: [Modifier]) -> NSDragOperation {
        NSDragOperation(modifiers.compactMap { modifier -> NSDragOperation? in
            switch modifier {
            case .control: .link
            case .option: .copy
            case .cmd: .generic
            case .shift: nil
            }
        })
    }

    /// The views under the point that take one of the pasteboard's types, the innermost first.
    private static func destinations(at point: NSPoint, in window: NSWindow, for pasteboard: NSPasteboard) -> [NSView] {
        let offeredNames = (pasteboard.types ?? []).map(\.rawValue)
        let offered = offeredNames.compactMap { UTType($0) }
        var found: [(view: NSView, depth: Int)] = []
        func visit(_ view: NSView, depth: Int) {
            guard !view.isHidden else { return }
            let takesDrag = view.registeredDraggedTypes.contains { registered in
                offeredNames.contains(registered.rawValue)
                    || UTType(registered.rawValue).map { wanted in offered.contains { $0.conforms(to: wanted) } } == true
            }
            if takesDrag, view.bounds.contains(view.convert(point, from: nil)) { found.append((view, depth)) }
            for child in view.subviews { visit(child, depth: depth + 1) }
        }
        if let root = window.contentView?.superview { visit(root, depth: 0) }
        return found.sorted { $0.depth > $1.depth }.map(\.view)
    }
}

/// The drag as the system would describe it to a destination view.
private final class VirtualDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    var draggingLocation = NSPoint.zero
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    let draggingDestinationWindow: NSWindow?
    let draggingSource: Any?
    let draggingSourceOperationMask: NSDragOperation
    let draggingSequenceNumber = 1

    init(pasteboard: NSPasteboard, window: NSWindow, source: Any, mask: NSDragOperation) {
        draggingPasteboard = pasteboard
        draggingDestinationWindow = window
        draggingSource = source
        draggingSourceOperationMask = mask
    }

    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}

    func enumerateDraggingItems(
        options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {
        var stop = ObjCBool(false)
        let found = draggingPasteboard.readObjects(forClasses: classes, options: searchOptions) ?? []
        for (index, object) in found.enumerated() {
            guard !stop.boolValue, let writer = object as? NSPasteboardWriting else { continue }
            block(NSDraggingItem(pasteboardWriter: writer), index, &stop)
        }
    }
}

// MARK: what may not start

/// A system drag that the app asked for. It never starts; `Commands.drag` delivers its drop inside the process.
private struct StartedDrag {
    let items: [NSDraggingItem]
    let source: AnyObject
    let session: NSDraggingSession
}

nonisolated(unsafe) private var startedDrag: StartedDrag?
/// Every blocked start of a system drag, also the ones through which no drop can be delivered.
nonisolated(unsafe) private var blockedDragStarts = 0
/// The window that the current drag moves, also set by the app's own `performDrag(with:)`.
nonisolated(unsafe) private var windowToDrag: NSWindow?
nonisolated(unsafe) private var keptSessions: [AnyObject] = []

/// Replaces every method that can start a system drag, or move or resize a window after the pointer. None calls
/// through.
@MainActor
func blockAllDragStarts() {
    let systemDragPrefixes = [
        "beginDragging", "_beginDragging", "dragImage", "_dragImage", "dragFile", "dragPromisedFiles", "startDrag",
        "_startDrag", "beginDrag", "_beginDrag",
    ]
    let windowDragPrefixes = [
        "performWindowDrag", "_beginWindowDrag", "_startWindowDrag", "_startWindowMove", "_tryWindowDrag",
        "_attemptWindowDrag", "_attemptTouchWindowDrag", "_beginATUWindowDrag", "_dragWindowRelativeToMouseDown",
        "_windowDragRecognized", "_resizeWithEvent",
    ]
    // The entry point SwiftUI uses on macOS 26, and the other public one: what they are asked to drag is kept.
    let sessionStarts = ["beginDraggingSessionWithItems:gesture:source:", "beginDraggingSessionWithItems:event:source:"]
    var blocked: [String] = []
    let classes = [
        "NSView", "NSWindow", "NSCoreDragManager", "NSDragManager", "NSApplication", "NSTableView", "NSOutlineView",
        "NSCollectionView", "NSToolbarView",
    ]
    for name in classes {
        guard let cls: AnyClass = NSClassFromString(name) else { continue }
        var count: UInt32 = 0
        guard let list = class_copyMethodList(cls, &count) else { continue }
        defer { free(list) }
        for index in 0..<Int(count) {
            let method = list[index]
            let selector = NSStringFromSelector(method_getName(method))
            let isSystemDrag = systemDragPrefixes.contains { selector.hasPrefix($0) }
            guard isSystemDrag || windowDragPrefixes.contains(where: { selector.hasPrefix($0) }) else { continue }
            var returnType = [CChar](repeating: 0, count: 8)
            method_getReturnType(method, &returnType, 8)
            let returnsObject = returnType[0] == CChar(UInt8(ascii: "@"))
            let block: Any = name == "NSView" && sessionStarts.contains(selector)
                ? recordedDragStart(selector)
                : refusedDragStart(
                    "\(name) \(selector)", isSystemDrag: isSystemDrag,
                    isAskedByApp: selector.hasPrefix("performWindowDrag"), returnsSession: returnsObject)
            method_setImplementation(method, imp_implementationWithBlock(block))
            blocked.append("\(name).\(selector)")
        }
    }
    let needed = sessionStarts.map { "NSView.\($0)" } + ["NSWindow.performWindowDragWithEvent:"]
    let missing = needed.filter { !blocked.contains($0) }
    say("drag blocked=\(blocked.count) gesture=\(blocked.contains(needed[0]) ? "yes" : "NO") names=\(blocked.joined(separator: ","))")
    if !missing.isEmpty {
        say("FATAL drag entry points not replaced: \(missing)")
        _exit(94)
    }
}

/// AppKit asks itself on every mouse down whether to drag the window, so of the window drags only those that the
/// app asks for fail a drag.
private func refusedDragStart(
    _ what: String, isSystemDrag: Bool, isAskedByApp: Bool, returnsSession: Bool
) -> @convention(block) (AnyObject) -> AnyObject? {
    { me in
        say("BLOCKED drag \(what) by \(type(of: me))")
        if isSystemDrag { blockedDragStarts += 1 }
        if isAskedByApp { windowToDrag = me as? NSWindow }
        guard returnsSession else { return nil }
        let session = class_createInstance(NSDraggingSession.self, 0) as AnyObject
        keptSessions.append(session)
        return session
    }
}

private func recordedDragStart(
    _ selector: String
) -> @convention(block) (AnyObject, NSArray, AnyObject, AnyObject) -> AnyObject {
    { me, items, _, source in
        say("BLOCKED drag NSView \(selector) by \(type(of: me))")
        blockedDragStarts += 1
        let session = class_createInstance(NSDraggingSession.self, 0) as! NSDraggingSession
        keptSessions.append(session)
        startedDrag = StartedDrag(items: items as? [NSDraggingItem] ?? [], source: source, session: session)
        return session
    }
}

/// What the window server does while it drags a window (see `WindowMove`).
@MainActor
private struct ServerWindowDrag {
    private let window: NSWindow
    private let originAtStart: NSPoint
    private let pointerAtStart: NSPoint

    init(of window: NSWindow, pointerDownAt point: NSPoint) {
        self.window = window
        originAtStart = window.frame.origin
        pointerAtStart = point
        NotificationCenter.default.post(name: NSWindow.willMoveNotification, object: window)
    }

    func follow(_ pointer: NSPoint) {
        func point(_ point: NSPoint) -> Point { Point(x: point.x, y: point.y) }
        let origin = WindowMove.origin(
            from: point(originAtStart), pointerFrom: point(pointerAtStart), to: point(pointer),
            windowHeight: window.frame.height,
            highestTop: Double(window.screen?.visibleFrame.maxY ?? .greatestFiniteMagnitude))
        window.setFrameOrigin(NSPoint(x: origin.x, y: origin.y))
    }
}

private extension Frame {
    init(_ rect: NSRect) { self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height) }
}
