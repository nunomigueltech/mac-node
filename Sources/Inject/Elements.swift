import AppKit
import UICore
import XCDriverCore

/// The app's accessibility tree as `macui` reports it, with the object behind each node, in the order of
/// `AccessibilityNode.flattened()`, so a match in the tree leads back to what to press.
@MainActor
struct Elements {
    typealias StandInPlace = (index: Int, count: Int, ownFrame: Frame)

    struct Element {
        let object: NSObject
        let window: NSWindow?
        /// Held so that the object's `accessibilityParent`, a weak reference in UIKit's elements, stays.
        var containers: [NSObject] = []
    }

    var roots: [AccessibilityNode] = []
    var elements: [Element] = []
    /// Segments whose own frame is false (see `hasStandInSegments`), with their place in their group and that frame;
    /// the tree gives them the group's frame.
    var standInSegments: [ObjectIdentifier: StandInPlace] = [:]

    static func read() -> Elements {
        flushViews()
        var reader = Reader()
        var roots = Server.shared.visible.filter { $0.sheetParent == nil && $0.parent == nil && !isToolTip($0) }
        if let front = Server.shared.keyWindow {
            var root = front
            while let up = root.sheetParent ?? root.parent { root = up }
            roots.removeAll { $0 === root }
            roots.insert(root, at: 0)
        }
        var result = Elements()
        for window in roots {
            if let node = reader.read(window: window) { result.roots.append(node) }
        }
        if let menu = capturedMenu { result.roots.append(reader.read(menu: menu)) }
        result.elements = reader.elements
        result.standInSegments = reader.standInSegments
        return result
    }

    /// What the tree lacks, for each of `elements` and so for each node of the flattened `roots`.
    func facts() -> [NodeFacts] {
        let server = Server.shared
        var focused: AnyObject? = server.keyWindow?.firstResponder
        if let editor = focused as? NSTextView, editor.isFieldEditor { focused = editor.delegate as AnyObject? }
        return elements.map { element in
            let object = element.object
            // Asked through accessibility, AppKit tells the menu's delegate that the menu closed, and an app may
            // drop its items then. The item itself says what is needed.
            if let item = object as? NSMenuItem {
                return NodeFacts(selected: false, focused: false, title: item.title, placeholder: "", hittable: nil)
            }
            let isFocused = object === focused || (object as? NSCell)?.controlView.map { $0 === focused } == true
                || server.flag("isAccessibilityFocused", object, default: false)
            return NodeFacts(
                selected: Self.isSelected(object),
                focused: isFocused, title: server.string("accessibilityTitle", object),
                placeholder: server.string("accessibilityPlaceholderValue", object),
                hittable: isHittable(element))
        }
    }

    static func isSelected(_ object: NSObject) -> Bool {
        let server = Server.shared
        let isChosenTab = server.string("accessibilityRole", object) == "AXRadioButton"
            && server.string("accessibilityValue", object) == "1"
        return isChosenTab || (object as? NSTableRowView)?.isSelected == true
            || server.flag("isAccessibilitySelected", object, default: false)
    }

    /// Whether a click at the element's centre would reach it: its window is the front one there, every container
    /// of the element holds that point, and the hit test there ends in the element, a child of it or a container of it.
    /// Nil for a menu item, which has no window.
    private func isHittable(_ element: Element) -> Bool? {
        guard let window = element.window else { return nil }
        let frame = Server.shared.frame(of: element.object)
        let centre = NSPoint(x: frame.midX, y: frame.midY)
        guard frame.width > 0, frame.height > 0, VirtualMouse.topWindow(at: centre) === window else { return false }
        let containers = Self.ancestors(of: element.object)
        // A point outside a container is scrolled or cut out of it.
        // A popover's accessibility parents go on into the window behind it, which does not cut it off. Nor does the
        // window behind a sheet cut off what UIKit's sheet, wider than it, shows.
        let outermost = containers.firstIndex {
            element.object is UIKitElement ? $0 === window : Server.shared.string("accessibilityRole", $0) == "AXPopover"
        }
        let isCutOff = containers.prefix(through: outermost ?? containers.count - 1).contains { container in
            let frame = Server.shared.frame(of: container)
            return !frame.isEmpty && !frame.contains(centre)
        }
        // AppKit's hit test does not reach into UIKit's elements.
        if let uiElement = element.object as? UIKitElement { return !isCutOff && uiElement.canBeClicked(at: centre) }
        guard !isCutOff, let hit = window.accessibilityHitTest(centre) as? NSObject else { return false }
        if containers.contains(where: { $0 === hit }) { return true }
        return hit === element.object || Self.ancestors(of: hit).contains { $0 === element.object }
    }

    /// Where the pointer goes on an element with this frame: its centre, or, where a scroll view cuts the centre off,
    /// the centre of the part it still shows. A click on a cut-off point reaches nothing and says nothing.
    static func pointerTarget(of object: NSObject, in frame: NSRect) -> NSPoint {
        let centre = NSPoint(x: frame.midX, y: frame.midY)
        let shown = ancestors(of: object)
            .filter { Server.shared.string("accessibilityRole", $0) == "AXScrollArea" }
            .reduce(frame) { $0.intersection(Server.shared.frame(of: $1)) }
        guard !shown.isEmpty, !shown.contains(centre) else { return centre }
        return NSPoint(x: shown.midX, y: shown.midY)
    }

    private static func ancestors(of object: NSObject) -> [NSObject] {
        let parent = NSSelectorFromString("accessibilityParent")
        func parentOf(_ child: NSObject) -> NSObject? {
            child.responds(to: parent) ? child.perform(parent)?.takeUnretainedValue() as? NSObject : nil
        }
        return Array(sequence(first: object, next: parentOf).dropFirst().prefix(60))
    }

    /// One element on its own, without its children.
    static func node(of object: NSObject) -> AccessibilityNode { Reader().makeNode(object) }

    static func isToolTip(_ window: NSWindow) -> Bool { "\(type(of: window))".contains("ToolTip") }

    /// The screen's height, which turns AppKit's bottom-left coordinates into the top-left ones of the tree.
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 1080 }

    static func topLeftFrame(of frame: NSRect) -> Frame {
        Frame(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
            .zeroedIfNotFinite
    }

    @MainActor
    private struct Reader {
        private static let maximumDepth = 60

        var elements: [Element] = []
        var standInSegments: [ObjectIdentifier: StandInPlace] = [:]
        private var seen = Set<ObjectIdentifier>()
        /// The objects around the one being read.
        private var containers: [NSObject] = []

        /// The window with its sheets and popovers as its last children.
        mutating func read(window: NSWindow) -> AccessibilityNode? {
            guard var node = read(window, in: window, depth: 0) else { return nil }
            for child in Server.shared.visible where child !== window && (child.sheetParent === window || child.parent === window) && !Elements.isToolTip(child) {
                if let childNode = read(window: child) { node.children.append(childNode) }
            }
            return node
        }

        private mutating func read(_ object: NSObject, in window: NSWindow, depth: Int) -> AccessibilityNode? {
            guard depth < Self.maximumDepth, seen.insert(ObjectIdentifier(object)).inserted else { return nil }
            // A sheet is among its parent's children, and its controls are clicked in the sheet.
            let window = object as? NSWindow ?? window
            elements.append(Element(object: object, window: window, containers: containers))
            containers.append(object)
            defer { containers.removeLast() }
            let firstDescendant = elements.count
            var node = makeNode(object)
            let selector = NSSelectorFromString("accessibilityChildren")
            var children: [Any] = (object as? NSWindow).flatMap(UIKitElement.elements(in:))
                ?? (object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() as? [Any] ?? [] : [])
            // A list in a hidden window does not always list its rows to accessibility. A row already read is skipped.
            if let table = object as? NSTableView {
                children += (Range(table.rows(in: table.visibleRect)) ?? 0..<0).compactMap {
                    table.rowView(atRow: $0, makeIfNecessary: true)
                }
            }
            // Where each child's elements end, so that the elements of one segment can be told from the next's.
            var ends = [firstDescendant]
            node.children = []
            for case let child as NSObject in children {
                guard let childNode = read(child, in: window, depth: depth + 1) else { continue }
                node.children.append(childNode)
                ends.append(elements.count)
            }
            if node.hasStandInSegments {
                for index in node.children.indices {
                    let ownFrame = node.children[index].frame
                    node.children[index].frame = node.frame
                    for element in elements[ends[index]..<ends[index + 1]] {
                        standInSegments[ObjectIdentifier(element.object)] = (index, node.children.count, ownFrame)
                    }
                }
            }
            return node
        }

        func makeNode(_ object: NSObject) -> AccessibilityNode {
            let server = Server.shared
            func text(_ name: String) -> String? {
                let value = server.string(name, object)
                return value.isEmpty ? nil : value
            }
            // Inside the app a list's row view has no role; another process sees it as a row of its table.
            let row = object as? NSTableRowView
            let role = row == nil ? server.string("accessibilityRole", object) : "AXRow"
            let subrole = row.map { $0.superview is NSOutlineView ? "AXOutlineRow" : "AXTableRow" }
                ?? text("accessibilitySubrole")
            let value = text("accessibilityValue")
            return AccessibilityNode(
                role: role, subrole: subrole, identifier: text("accessibilityIdentifier"),
                label: AccessibilityNode.label(
                    role: role, description: text("accessibilityLabel"), title: text("accessibilityTitle"), value: value),
                value: value, frame: Elements.topLeftFrame(of: server.frame(of: object)),
                enabled: server.flag("isAccessibilityEnabled", object, default: true))
        }

        /// What XCUITest reports: the accessibility identifier, else the item's own, else its action.
        private static func identifier(of item: NSMenuItem) -> String? {
            let identifier = item.accessibilityIdentifier()
            guard identifier.isEmpty else { return identifier }
            let ownIdentifier = item.identifier?.rawValue ?? ""
            return ownIdentifier.isEmpty ? item.action.map(NSStringFromSelector) : ownIdentifier
        }

        mutating func read(menu: NSMenu) -> AccessibilityNode {
            elements.append(Element(object: menu, window: nil))
            var node = AccessibilityNode(role: "AXMenu")
            for item in menu.items where !item.isSeparatorItem && !item.isHidden {
                elements.append(Element(object: item, window: nil))
                var itemNode = AccessibilityNode(
                    role: "AXMenuItem", identifier: Self.identifier(of: item),
                    label: item.title, value: item.state == .on ? "1" : nil, enabled: item.isEnabled)
                if let submenu = item.submenu {
                    // A refused item's menu belongs to another process or acts there, so the app's side is not asked.
                    if Commands.isAvailable(item) { Server.shared.refresh(submenu) } else { submenu.update() }
                    itemNode.children = [read(menu: submenu)]
                }
                node.children.append(itemNode)
            }
            return node
        }
    }
}
