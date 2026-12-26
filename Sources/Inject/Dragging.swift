import AppKit
import UICore
import UniformTypeIdentifiers
import XCDriverCore

/// A drag with the virtual mouse. Where the app answers it with a system drag, which never starts, the drop
/// is delivered to the view under the end point inside the process.
extension Commands {
    private static let dragSteps = 12
    private static let dragStepSeconds: TimeInterval = 0.03
    private static let pressBeforeDragSeconds: TimeInterval = 0.15

    static func drag(_ drag: DriverDrag, _ done: @escaping (Error?) -> Void) throws {
        let from = try dragPoint(of: drag.from)
        let to = try dragPoint(of: drag.to)
        // Scrolling the end into view can move the start.
        guard try dragPoint(of: drag.from) == from else {
            throw MacUIError.invalidInput("Both ends of the drag cannot be in view at once; scroll first or drag between points")
        }
        guard let window = VirtualMouse.topWindow(at: from), let endWindow = VirtualMouse.topWindow(at: to) else {
            throw MacUIError.invalidInput("No window at that point")
        }
        if let hit = window.accessibilityHitTest(from) as? NSObject { try checkIsEnabled(hit) }
        capturedMenu = nil
        makeKey(window)
        VirtualMouse.move(to: from)
        VirtualMouse.modifiers = flags(of: drag.modifiers)
        startedDrag = nil
        let blockedBefore = blockedDragStarts

        func post(_ type: NSEvent.EventType, _ point: NSPoint) {
            VirtualMouse.location = point
            VirtualMouse.isButtonDown = type != .leftMouseUp
            lastPoint = point
            server.post(VirtualMouse.event(type, point, window))
        }
        func release(at point: NSPoint, _ error: Error?) {
            post(.leftMouseUp, point)
            done(error)
        }
        func move(step: Int) {
            if let started = startedDrag {
                return deliverDrop(of: started, from: from, to: to, in: endWindow, holdSeconds: drag.holdSeconds) {
                    release(at: to, $0)
                }
            }
            guard blockedDragStarts == blockedBefore else {
                return release(at: from, MacUIError.invalidInput(
                    "The app answered this drag with a system drag that a live session cannot imitate; nothing was dropped"))
            }
            guard step <= dragSteps else { return server.after(drag.holdSeconds) { release(at: to, nil) } }
            post(.leftMouseDragged, point(between: from, and: to, step: step))
            server.after(dragStepSeconds) { move(step: step + 1) }
        }
        post(.leftMouseDown, from)
        server.after(pressBeforeDragSeconds) { move(step: 1) }
    }

    private static func dragPoint(of end: DragEndpoint) throws -> NSPoint {
        switch end {
        case .elementIdentifier(let identifier): return try hoverPoint(.identifier(identifier))
        case .elementLabel(let label): return try hoverPoint(.label(label))
        case .windowPoint(let point): return screenPoint(of: point)
        }
    }

    private static func point(between from: NSPoint, and to: NSPoint, step: Int) -> NSPoint {
        let part = CGFloat(step) / CGFloat(dragSteps)
        return NSPoint(x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part)
    }

    // MARK: the drop

    /// What AppKit does between the start of a drag and its end, for the views of this app.
    private static func deliverDrop(
        of started: StartedDrag, from: NSPoint, to: NSPoint, in window: NSWindow, holdSeconds: Double,
        _ done: @escaping (Error?) -> Void
    ) {
        // The copy's own drag pasteboard, never the system's.
        let pasteboard = NSPasteboard(name: .drag)
        pasteboard.clearContents()
        pasteboard.writeObjects(started.items.compactMap { $0.item as? NSPasteboardWriting })
        let source = started.source as? NSDraggingSource
        source?.draggingSession?(started.session, willBeginAt: from)
        let mask = source?.draggingSession(started.session, sourceOperationMaskFor: .withinApplication) ?? .every
        let info = VirtualDrag(pasteboard: pasteboard, window: window, source: started.source, mask: mask)
        var destination: NSView?
        var operation: NSDragOperation = []

        func end(_ error: Error?) {
            source?.draggingSession?(started.session, endedAt: to, operation: error == nil ? operation : [])
            done(error)
        }
        func drop() {
            let refusal = MacUIError.invalidInput("Nothing at the end point accepts this drag; nothing was dropped")
            guard let destination, !operation.isEmpty else { return end(refusal) }
            guard destination.prepareForDragOperation(info), destination.performDragOperation(info) else {
                destination.draggingExited(info)
                return end(refusal)
            }
            destination.concludeDragOperation(info)
            // Optional, and a table view has none.
            if destination.responds(to: #selector(NSDraggingDestination.draggingEnded(_:))) {
                destination.draggingEnded(info)
            }
            end(nil)
        }
        func moveOver(step: Int) {
            let over = point(between: from, and: to, step: step)
            VirtualMouse.location = over
            info.draggingLocation = window.convertPoint(fromScreen: over)
            var next: NSView?
            operation = []
            // Asked from the innermost view out until one takes the drag, as AppKit does.
            for view in destinations(at: info.draggingLocation, in: window, for: pasteboard) {
                operation = view === destination ? view.draggingUpdated(info) : view.draggingEntered(info)
                if !operation.isEmpty {
                    next = view
                    break
                }
                if view !== destination { view.draggingExited(info) }
            }
            if destination !== next { destination?.draggingExited(info) }
            destination = next
            guard step < dragSteps else { return server.after(holdSeconds) { drop() } }
            server.after(dragStepSeconds) { moveOver(step: step + 1) }
        }
        moveOver(step: 1)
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
