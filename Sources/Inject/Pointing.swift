import AppKit
import UICore
import XCDriverCore

/// Clicks with another button or twice, the resting pointer, and the lists of menus.
extension Commands {
    static func click(_ target: DragEndpoint, button: MouseButton, count: Int, modifiers: [Modifier]) throws {
        // Held until the reply: the app reads them when it takes the events from its queue.
        VirtualMouse.modifiers = flags(of: modifiers)
        switch target {
        case .elementIdentifier(let identifier): try press(.identifier(identifier), button: button, count: count)
        case .elementLabel(let label): try press(.label(label), button: button, count: count)
        case .windowPoint(let point): try press(at: screenPoint(of: point), button: button, count: count)
        }
    }

    static func hover(_ target: DragEndpoint) throws {
        let point: NSPoint
        switch target {
        case .elementIdentifier(let identifier): point = try hoverPoint(.identifier(identifier))
        case .elementLabel(let label): point = try hoverPoint(.label(label))
        case .windowPoint(let windowPoint): point = screenPoint(of: windowPoint)
        }
        VirtualMouse.move(to: point)
        lastPoint = point
        tellHostingView(at: point)
    }

    static func hoverPoint(_ query: ElementQuery) throws -> NSPoint {
        let (element, _, isStandIn) = try findElement(query)
        if isStandIn { throw makeStandInError(query) }
        return try centre(of: element, standInFrame: nil, query)
    }

    /// SwiftUI shows its hover effects only when the hosting view under the pointer is told directly: the events
    /// that `VirtualMouse.move` makes for its tracking area do not reach them.
    private static func tellHostingView(at point: NSPoint) {
        guard let window = VirtualMouse.topWindow(at: point), let root = window.contentView?.superview else { return }
        var view = root.hitTest(window.convertPoint(fromScreen: point))
        while let here = view, !String(describing: Swift.type(of: here)).contains("HostingView") { view = here.superview }
        view?.mouseMoved(with: VirtualMouse.event(.mouseMoved, point, window))
    }

    /// Sends a wheel event to the view under the point, or under the middle of the key window without one.
    static func scroll(_ direction: ScrollDirection, amount: Int, at windowPoint: Point?) throws {
        let middle = server.keyWindow.map { NSPoint(x: $0.frame.midX, y: $0.frame.midY) }
        guard let point = windowPoint.map({ screenPoint(of: $0) }) ?? middle,
            let window = VirtualMouse.topWindow(at: point), let root = window.contentView?.superview,
            let view = root.hitTest(window.convertPoint(fromScreen: point))
        else { throw MacUIError.invalidInput("No window at that point") }
        if let hit = window.accessibilityHitTest(point) as? NSObject { try checkIsEnabled(hit) }
        capturedMenu = nil
        VirtualMouse.move(to: point)
        lastPoint = point
        let scrollViews = sequence(first: view, next: \.superview).compactMap { $0 as? NSScrollView }
        let canScrollThere = scrollViews.contains { canScroll($0, direction) }
        let delta = ScrollDelta.delta(for: direction, amount: amount)
        view.scrollWheel(with: try VirtualMouse.scrollEvent(deltaX: delta.deltaX, deltaY: delta.deltaY, point, window))
        // The event is sent all the same: a view may use the wheel for something else than a scroll view.
        guard canScrollThere else {
            throw MacUIError.invalidInput("No scroll view at that point can scroll \(direction.rawValue): it is at its end, "
                + "or nothing there scrolls that way")
        }
    }

    private static func canScroll(_ scrollView: NSScrollView, _ direction: ScrollDirection) -> Bool {
        guard let document = scrollView.documentView else { return false }
        let visible = scrollView.contentView.bounds, all = document.frame
        let slack = 0.5
        let isBeforeHigher = visible.minY > all.minY + slack, isBeyondHigher = visible.maxY < all.maxY - slack
        switch direction {
        case .left: return visible.minX > all.minX + slack
        case .right: return visible.maxX < all.maxX - slack
        case .up: return scrollView.contentView.isFlipped ? isBeforeHigher : isBeyondHigher
        case .down: return scrollView.contentView.isFlipped ? isBeyondHigher : isBeforeHigher
        }
    }

    static func screenPoint(of windowPoint: Point) -> NSPoint {
        let canvas = Picture.canvas
        return NSPoint(x: canvas.minX + windowPoint.x, y: canvas.maxY - windowPoint.y)
    }

    // MARK: menus

    /// With a path, that menu of the menu bar; else the open menu, or the bar's titles when none is open.
    static func listMenu(_ path: [String]) throws -> [MenuEntry] {
        let menu = try path.isEmpty ? capturedMenu ?? findMenu(path) : findMenu(path)
        if menu !== NSApp.mainMenu { server.refresh(menu) }
        return menu.items.filter { !$0.isSeparatorItem && !$0.isHidden }.map { item in
            MenuEntry(
                title: menu === NSApp.mainMenu ? item.submenu?.title ?? item.title : item.title,
                enabled: item.isEnabled, checked: item.state == .on, shortcut: shortcut(of: item),
                hasSubmenu: item.submenu != nil, available: isAvailable(item))
        }
    }

    private static let keySymbols = [
        "\r": "↩", "\t": "⇥", " ": "Space", "\u{1b}": "⎋", "\u{8}": "⌫", "\u{7f}": "⌫", "\u{F728}": "⌦",
        "\u{F700}": "↑", "\u{F701}": "↓", "\u{F702}": "←", "\u{F703}": "→", "\u{F729}": "↖", "\u{F72B}": "↘",
        "\u{F72C}": "⇞", "\u{F72D}": "⇟",
    ]

    static func shortcut(of item: NSMenuItem) -> String? {
        item.keyEquivalent.isEmpty ? nil : shortcut(key: item.keyEquivalent, modifiers: item.keyEquivalentModifierMask)
    }

    /// The keys as a menu shows them, for example "⇧⌘F".
    static func shortcut(key: String, modifiers: NSEvent.ModifierFlags) -> String {
        // An upper-case key equivalent means shift, without the mask saying so.
        let isShifted = modifiers.contains(.shift) || key != key.lowercased()
        let symbols = (modifiers.contains(.control) ? "⌃" : "") + (modifiers.contains(.option) ? "⌥" : "")
            + (isShifted ? "⇧" : "") + (modifiers.contains(.command) ? "⌘" : "")
        return symbols + (keySymbols[key] ?? key.uppercased())
    }
}
