import AppKit
import UICore
import XCDriverCore

/// Clicks with another button or twice, the resting pointer, and the lists of menus.
extension Commands {
    static func click(
        _ target: DragEndpoint, button: MouseButton, count: Int, modifiers: [Modifier],
        _ done: @escaping (Error?) -> Void
    ) throws {
        // Held until the reply: the app reads them when it takes the events from its queue.
        VirtualMouse.modifiers = flags(of: modifiers)
        switch target {
        case .elementIdentifier(let identifier): try press(.identifier(identifier), button: button, count: count, done)
        case .elementLabel(let label): try press(.label(label), button: button, count: count, done)
        case .windowPoint(let point):
            try press(at: screenPoint(of: point), button: button, count: count)
            done(nil)
        }
    }

    static func hover(_ target: DragEndpoint) throws {
        if let item = try findMenuItem(target) { return try point(at: item) }
        pointAway()
        let point: NSPoint
        switch target {
        case .elementIdentifier(let identifier): point = try hoverPoint(.identifier(identifier))
        case .elementLabel(let label): point = try hoverPoint(.label(label))
        case .windowPoint(let windowPoint): point = screenPoint(of: windowPoint)
        }
        try VirtualMouse.move(to: point)
        lastPoint = point
        tellHostingView(at: point)
    }

    private static func findMenuItem(_ target: DragEndpoint) throws -> NSMenuItem? {
        guard capturedMenu != nil else { return nil }
        switch target {
        case .elementIdentifier(let identifier): return try findElement(.identifier(identifier)).element.object as? NSMenuItem
        case .elementLabel(let label): return try findElement(.label(label)).element.object as? NSMenuItem
        case .windowPoint: return nil
        }
    }

    static func hoverPoint(_ query: ElementQuery, reveals: Bool = true) throws -> NSPoint {
        let (element, _, standIn) = try findElement(query)
        if standIn != nil { throw makeStandInError(query) }
        return try centre(of: element, standInFrame: nil, query, reveals: reveals)
    }

    /// SwiftUI shows its hover effects only when the hosting view under the pointer is told directly: the events
    /// that `VirtualMouse.move` makes for its tracking area do not reach them.
    private static func tellHostingView(at point: NSPoint) {
        guard let window = VirtualMouse.topWindow(at: point), let root = window.contentView?.superview else { return }
        var view = root.hitTest(window.convertPoint(fromScreen: point))
        while let here = view, !String(describing: Swift.type(of: here)).contains("HostingView") { view = here.superview }
        view?.mouseMoved(with: VirtualMouse.event(.mouseMoved, point, window))
    }

    /// Sends a wheel event to the view under the point, or under the middle of the key window without one, and
    /// succeeds when a scroll view there has then moved.
    static func scroll(
        _ direction: ScrollDirection, amount: Int, at windowPoint: Point?, _ done: @escaping (Error?) -> Void
    ) throws {
        let middle = server.keyWindow.map { NSPoint(x: $0.frame.midX, y: $0.frame.midY) }
        guard let point = windowPoint.map({ screenPoint(of: $0) }) ?? middle,
            let window = VirtualMouse.topWindow(at: point), let root = window.contentView?.superview,
            let view = root.hitTest(window.convertPoint(fromScreen: point))
        else { throw MacUIError.invalidInput("No window at that point") }
        capturedMenu = nil
        try VirtualMouse.move(to: point)
        lastPoint = point
        let scrollViews = sequence(first: view, next: \.superview).compactMap { $0 as? NSScrollView }
        flushViews()
        let originsBefore = scrollOrigins(of: scrollViews)
        let delta = ScrollDelta.delta(for: direction, amount: amount)
        view.scrollWheel(with: try VirtualMouse.scrollEvent(deltaX: delta.deltaX, deltaY: delta.deltaY, point, window))
        // Some views move later, with an animation or after other work on the main thread.
        let deadline = Date(timeIntervalSinceNow: scrollStartSeconds)
        func waitForMovement() {
            if scrollOrigins(of: scrollViews) != originsBefore { return done(nil) }
            guard Date() < deadline else {
                return done(MacUIError.invalidInput("No scroll view at that point scrolled \(direction.rawValue): "
                    + "it is at its end, or nothing there scrolls that way"))
            }
            server.after(0.05, waitForMovement)
        }
        waitForMovement()
    }

    private static let scrollStartSeconds: TimeInterval = 0.5

    static func scrollOrigins(of scrollViews: [NSScrollView]) -> [NSPoint] {
        scrollViews.map(\.contentView.bounds.origin)
    }

    static func screenPoint(of windowPoint: Point) -> NSPoint {
        let canvas = Picture.canvas
        return NSPoint(x: canvas.minX + windowPoint.x, y: canvas.maxY - windowPoint.y)
    }

    // MARK: menus

    /// With a path, that submenu of the open menu or that menu of the menu bar; else the open menu, or the bar's titles when none is open.
    static func listMenu(_ path: [String]) throws -> [MenuEntry] {
        let menu = try path.isEmpty ? capturedMenu ?? findMenu(path) : findMenu(path, in: openMenu(holding: path))
        if menu !== NSApp.mainMenu { server.refresh(menu) }
        // The open menu is listed as its picture shows it: without the alternates that AppKit folds away.
        let isOpen = capturedMenu != nil && menu !== NSApp.mainMenu && (path.isEmpty || openMenu(holding: path) != nil)
        return menu.items.filter { !$0.isSeparatorItem && !$0.isHidden && !(isOpen && $0.isFoldedAway) }.map { item in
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
