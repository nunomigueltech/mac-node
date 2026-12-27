import AppKit
import UICore
import XCDriverCore

// What the pointer does in the menu that a right-click, pull-down or pop-up button opened, and what of it is open.

extension Commands {
    /// The pointer resting on `item` of the open menu: highlights it and opens its submenu, which closes any other.
    /// A disabled item highlights nothing.
    static func point(at item: NSMenuItem) throws {
        guard let path = capturedMenu.flatMap({ indexPath(to: item, in: $0) }) else {
            throw MacUIError.invalidInput("\(item.title.debugDescription) is not in an open menu")
        }
        guard item.canBeHighlighted else {
            return highlightedMenuPath = path.dropLast() + [MenuArrows.noItem]
        }
        guard let submenu = item.submenu else { return highlightedMenuPath = path }
        try checkStaysHidden(item)
        server.refresh(submenu)
        highlightedMenuPath = path + [MenuArrows.noItem]
    }

    /// The pointer leaves the open menu: its submenus close and nothing stays highlighted.
    static func pointAway() {
        if capturedMenu != nil { highlightedMenuPath = [] }
    }

    /// The indices that lead from `menu` to `item`, or nil where it is not in it. Searched downwards: not every
    /// submenu of a system menu knows the menu above it.
    private static func indexPath(to item: NSMenuItem, in menu: NSMenu) -> [Int]? {
        for (index, here) in menu.items.enumerated() {
            if here === item { return [index] }
            if let rest = here.submenu.flatMap({ indexPath(to: item, in: $0) }) { return [index] + rest }
        }
        return nil
    }

    /// An item is chosen through the submenus that lead to it, so each of them must be one that opens.
    static func checkIsReachable(_ item: NSMenuItem) throws {
        for root in [capturedMenu, NSApp.mainMenu].compactMap({ $0 }) {
            guard let path = indexPath(to: item, in: root) else { continue }
            var menu: NSMenu? = root
            for index in path.dropLast() {
                guard let opener = menu?.items[index] else { return }
                guard opener.isEnabled, !opener.isHidden else { throw makeDisabledItemError(opener.title) }
                try checkStaysHidden(opener)
                menu = opener.submenu
            }
            return
        }
    }

    /// The open menu, where the path starts in it rather than in the menu bar.
    static func openMenu(holding path: [String]) -> NSMenu? {
        guard let menu = capturedMenu, let title = path.first else { return nil }
        return menu.items.contains { !$0.isHidden && ($0.title == title || $0.submenu?.title == title) } ? menu : nil
    }
}

/// The menus that are open, outermost first: the captured one and the submenus that the highlight has entered.
@MainActor
func openMenuChain() -> [NSMenu] {
    guard var menu = capturedMenu else { return [] }
    var chain = [menu]
    for index in highlightedMenuPath.dropLast() {
        guard menu.items.indices.contains(index), let submenu = menu.items[index].submenu else { break }
        chain.append(submenu)
        menu = submenu
    }
    return chain
}

nonisolated(unsafe) private var toldOpen: [NSMenu] = []

/// Tells each menu's delegate that its menu opened or closed, as AppKit does around showing it: an app may fill or
/// drop its items then.
func tellDelegatesOfOpenMenus() {
    MainActor.assumeIsolated {
        let chain = openMenuChain()
        let closed = toldOpen.filter { menu in !chain.contains { $0 === menu } }
        let opened = chain.filter { menu in !toldOpen.contains { $0 === menu } }
        toldOpen = chain
        for menu in closed.reversed() { menu.delegate?.menuDidClose?(menu) }
        for menu in opened { menu.delegate?.menuWillOpen?(menu) }
    }
}

extension NSMenuItem {
    var canBeHighlighted: Bool {
        MenuArrows.canHighlight(
            isEnabled: isEnabled, isHidden: isHidden, isSeparator: isSeparatorItem, isSectionHeader: isSectionHeader)
    }
}
