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

/// What takes the place of one of NSMenu's ways onto the screen. The two ways that say where the menu lies keep that,
/// for the picture.
func makePopUpBlock(_ name: String, isClass: Bool) -> Any {
    switch name {
    case MenuParts.relativeToRect where !isClass:
        return { (menu: NSMenu, rect: NSRect, view: NSView, width: CGFloat, flags: UInt, provider: AnyObject?) in
            // The provider is a block, which may still be on the caller's stack: it is kept for every picture.
            let kept = (provider as? NSObject)?.copy() as AnyObject?
            MainActor.assumeIsolated {
                capture(menu, .relativeToRect(rect, in: view, width: width, flags: flags, selectedIndexProvider: kept))
            }
        } as @convention(block) (NSMenu, NSRect, NSView, CGFloat, UInt, AnyObject?) -> Void
    case "popUpMenuPositioningItem:atLocation:inView:" where !isClass:
        return { (menu: NSMenu, item: NSMenuItem?, location: NSPoint, view: NSView?) -> Bool in
            MainActor.assumeIsolated {
                capture(menu, .positioningItem(item, at: location, in: view))
                highlightAtStart(item)
            }
            return false
        } as @convention(block) (NSMenu, NSMenuItem?, NSPoint, NSView?) -> Bool
    default:
        // A class method gets the menu as its first argument; an instance method is the menu.
        return { (me: AnyObject, first: AnyObject?) -> Int in
            MainActor.assumeIsolated {
                capture((isClass ? first : me) as? NSMenu)
                highlightAtStart(first as? NSMenuItem)
            }
            return 0
        } as @convention(block) (AnyObject, AnyObject?) -> Int
    }
}

/// A menu asked to open with an item under the pointer starts highlighted there.
@MainActor
private func highlightAtStart(_ item: NSMenuItem?) {
    if let item, let index = capturedMenu?.items.firstIndex(of: item) { highlightedMenuPath = [index] }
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
            isEnabled: isEnabled, isHidden: isHidden, isSeparator: isSeparatorItem, isSectionHeader: isSectionHeader,
            isFoldedAway: isFoldedAway)
    }

    /// Whether AppKit shows the item above in its place, until the modifier keys of this alternate are held.
    var isFoldedAway: Bool {
        guard isAlternate, let menu, let index = menu.items.firstIndex(of: self),
            let above = menu.items[..<index].last(where: { !$0.isHidden })
        else { return false }
        return MenuArrows.foldsAway(
            key: keyEquivalent, modifiers: keyEquivalentModifierMask.rawValue, above: above.keyEquivalent,
            modifiers: above.keyEquivalentModifierMask.rawValue)
    }
}
