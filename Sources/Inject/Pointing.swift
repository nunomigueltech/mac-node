import AppKit
import UICore
import XCDriverCore

/// Clicks with another button or twice, the resting pointer, and the lists of menus.
extension Commands {
    static func click(_ target: DragEndpoint, button: MouseButton, count: Int) throws {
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

    private static func hoverPoint(_ query: ElementQuery) throws -> NSPoint {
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

    private static func screenPoint(of windowPoint: Point) -> NSPoint {
        let canvas = Picture.canvas
        return NSPoint(x: canvas.minX + windowPoint.x, y: canvas.maxY - windowPoint.y)
    }

    // MARK: menus

    /// With a path, that menu of the menu bar; else the open menu, or the bar's titles when none is open.
    static func listMenu(_ path: [String]) throws -> [MenuEntry] {
        var menu = path.isEmpty ? capturedMenu ?? NSApp.mainMenu : NSApp.mainMenu
        for title in path {
            let item = try findItem(title, in: menu).item
            guard let submenu = item.submenu else { throw MacUIError.invalidInput("\(title) has no submenu") }
            server.refresh(submenu)
            menu = submenu
        }
        guard let menu else { throw MacUIError.invalidInput("The app has no menu bar") }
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

    private static func shortcut(of item: NSMenuItem) -> String? {
        let key = item.keyEquivalent
        guard !key.isEmpty else { return nil }
        let modifiers = item.keyEquivalentModifierMask
        // An upper-case key equivalent means shift, without the mask saying so.
        let isShifted = modifiers.contains(.shift) || key != key.lowercased()
        let symbols = (modifiers.contains(.control) ? "⌃" : "") + (modifiers.contains(.option) ? "⌥" : "")
            + (isShifted ? "⇧" : "") + (modifiers.contains(.command) ? "⌘" : "")
        return symbols + (keySymbols[key] ?? key.uppercased())
    }
}
