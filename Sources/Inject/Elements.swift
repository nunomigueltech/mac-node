import AppKit
import UICore
import XCDriverCore

/// The app's accessibility tree as `macui` reports it, with the object behind each node, in the order of
/// `AccessibilityNode.flattened()`, so a match in the tree leads back to what to press.
@MainActor
struct Elements {
    struct Element {
        let object: NSObject
        let window: NSWindow?
    }

    var roots: [AccessibilityNode] = []
    var elements: [Element] = []
    /// Segments whose own frame is false (see `hasStandInSegments`); the tree gives them their group's.
    var standInSegments = Set<ObjectIdentifier>()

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

    /// One element on its own, without its children.
    static func node(of object: NSObject) -> AccessibilityNode { Reader().makeNode(object) }

    static func isToolTip(_ window: NSWindow) -> Bool { "\(type(of: window))".contains("ToolTip") }

    /// The screen's height, which turns AppKit's bottom-left coordinates into the top-left ones of the tree.
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 1080 }

    static func topLeftFrame(of frame: NSRect) -> Frame {
        Frame(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }

    @MainActor
    private struct Reader {
        private static let maximumDepth = 60

        var elements: [Element] = []
        var standInSegments = Set<ObjectIdentifier>()
        private var seen = Set<ObjectIdentifier>()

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
            elements.append(Element(object: object, window: window))
            let firstDescendant = elements.count
            var node = makeNode(object)
            let selector = NSSelectorFromString("accessibilityChildren")
            if object.responds(to: selector), let children = object.perform(selector)?.takeUnretainedValue() as? [Any] {
                node.children = children.compactMap { $0 as? NSObject }.compactMap { read($0, in: window, depth: depth + 1) }
            }
            if node.hasStandInSegments {
                for index in node.children.indices { node.children[index].frame = node.frame }
                standInSegments.formUnion(elements[firstDescendant...].map { ObjectIdentifier($0.object) })
            }
            return node
        }

        func makeNode(_ object: NSObject) -> AccessibilityNode {
            let server = Server.shared
            func text(_ name: String) -> String? {
                let value = server.string(name, object)
                return value.isEmpty ? nil : value
            }
            let role = server.string("accessibilityRole", object)
            let value = text("accessibilityValue")
            return AccessibilityNode(
                role: role, subrole: text("accessibilitySubrole"), identifier: text("accessibilityIdentifier"),
                label: AccessibilityNode.label(
                    role: role, description: text("accessibilityLabel"), title: text("accessibilityTitle"), value: value),
                value: value, frame: Elements.topLeftFrame(of: server.frame(of: object)),
                enabled: server.flag("isAccessibilityEnabled", object, default: true))
        }

        mutating func read(menu: NSMenu) -> AccessibilityNode {
            elements.append(Element(object: menu, window: nil))
            var node = AccessibilityNode(role: "AXMenu")
            for item in menu.items where !item.isSeparatorItem && !item.isHidden {
                elements.append(Element(object: item, window: nil))
                var itemNode = AccessibilityNode(
                    role: "AXMenuItem", identifier: item.accessibilityIdentifier().isEmpty ? nil : item.accessibilityIdentifier(),
                    label: item.title, value: item.state == .on ? "1" : nil, enabled: item.isEnabled)
                if let submenu = item.submenu {
                    submenu.update()
                    itemNode.children = [read(menu: submenu)]
                }
                node.children.append(itemNode)
            }
            return node
        }
    }
}
