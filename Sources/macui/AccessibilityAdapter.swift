import AppKit
import ApplicationServices
import Foundation
import UICore

/// The target's accessibility tree, with the live element of each node in `elements` in the same
/// document order as `AccessibilityNode.flattened()`.
struct LiveAccessibilityTree {
    let roots: [AccessibilityNode]
    let elements: [AXUIElement]
}

enum PressOutcome {
    case pressed
    /// The element has no press action; the caller clicks this screen point (after the point guard).
    case needsClick(at: Point)
}

/// Reads and drives the accessibility tree of the one application the target names.
struct AccessibilityAdapter {
    private static let messagingTimeoutSeconds: Float = 5
    private static let pressActionName = kAXPressAction as String

    let target: ExpectedTarget
    private let application: AXUIElement

    init(target: ExpectedTarget) {
        self.target = target
        application = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(application, Self.messagingTimeoutSeconds)
    }

    /// Refuses a screen point that the window server says lands on an element of another process.
    /// Needs the Accessibility permission.
    func checkElementAtPoint(_ screenPoint: Point) throws {
        var element: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(
            AXUIElementCreateSystemWide(), Float(screenPoint.x), Float(screenPoint.y), &element)
        var hit = ElementHit.failed(errorCode: status.rawValue)
        if status == .success, let element {
            var elementPID: pid_t = 0
            let pidStatus = AXUIElementGetPid(element, &elementPID)
            hit = pidStatus == .success ? .element(pid: elementPID) : .failed(errorCode: pidStatus.rawValue)
        }
        try TargetGuard.checkHitElement(hit, at: screenPoint, expected: target) { pid in
            NSRunningApplication(processIdentifier: pid)?.localizedName ?? "process \(pid)"
        }
    }

    func readTree(maxDepth: Int) -> LiveAccessibilityTree {
        var elements: [AXUIElement] = []
        let root = buildNode(application, depth: 1, maxDepth: maxDepth, elements: &elements)
        return LiveAccessibilityTree(roots: [root], elements: elements)
    }

    func press(_ query: ElementQuery) throws -> PressOutcome {
        let tree = readTree(maxDepth: MacUICommandLine.defaultMaxDepth)
        let nodes = tree.roots.flatMap { $0.flattened() }
        let index = try query.indexOfSingleMatch(in: nodes)
        let element = tree.elements[index]
        try checkOwnership(of: element)
        guard actionNames(of: element).contains(Self.pressActionName) else {
            return .needsClick(at: nodes[index].frame.center)
        }
        try perform(Self.pressActionName, on: element)
        return .pressed
    }

    /// Presses the menu item reached by following `titles` from the menu bar.
    func selectMenuItem(_ titles: [String]) throws {
        guard let menuBar = elementAttribute(application, kAXMenuBarAttribute) else {
            throw MacUIError.invalidInput("\(target.displayName) has no menu bar")
        }
        var container = menuBar
        for title in titles {
            let matches = menuEntries(of: container).filter { textAttribute($0, kAXTitleAttribute) == title }
            guard let item = matches.first else {
                throw MacUIError.invalidInput("No menu item \(title.debugDescription) found in \(titles.joined(separator: " > "))")
            }
            try checkOwnership(of: item)
            container = item
        }
        try perform(Self.pressActionName, on: container)
    }

    func resizeMainWindow(to size: Size) throws {
        guard
            let window = elementAttribute(application, kAXFocusedWindowAttribute)
                ?? elementAttribute(application, kAXMainWindowAttribute)
        else { throw MacUIError.invalidInput("\(target.displayName) has no focused or main window to resize") }
        try checkOwnership(of: window)
        var cgSize = CGSize(width: size.width, height: size.height)
        guard let sizeValue = AXValueCreate(.cgSize, &cgSize) else {
            throw MacUIError.internalFailure("Cannot build a size value for \(size)")
        }
        let status = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        guard status == .success else {
            throw MacUIError.internalFailure("Cannot resize the window: accessibility error \(status.rawValue)")
        }
    }

    private func checkOwnership(of element: AXUIElement) throws {
        var elementPID: pid_t = 0
        guard AXUIElementGetPid(element, &elementPID) == .success else {
            throw MacUIError.refused("Cannot tell which process owns the element")
        }
        try TargetGuard.checkElementOwnership(elementPID: elementPID, expected: target)
    }

    private func perform(_ actionName: String, on element: AXUIElement) throws {
        let status = AXUIElementPerformAction(element, actionName as CFString)
        guard status == .success else {
            throw MacUIError.internalFailure("Accessibility action \(actionName) failed: error \(status.rawValue)")
        }
    }

    private func buildNode(
        _ element: AXUIElement, depth: Int, maxDepth: Int, elements: inout [AXUIElement]
    ) -> AccessibilityNode {
        elements.append(element)
        let children =
            depth < maxDepth
            ? childElements(of: element).map { buildNode($0, depth: depth + 1, maxDepth: maxDepth, elements: &elements) }
            : []
        let role = textAttribute(element, kAXRoleAttribute) ?? "unknown"
        let value = valueText(of: element)
        return AccessibilityNode(
            role: role,
            subrole: textAttribute(element, kAXSubroleAttribute),
            identifier: textAttribute(element, kAXIdentifierAttribute),
            label: AccessibilityNode.label(
                role: role, description: textAttribute(element, kAXDescriptionAttribute),
                title: textAttribute(element, kAXTitleAttribute), value: value),
            value: value,
            frame: frame(of: element),
            enabled: (attribute(element, kAXEnabledAttribute) as? Bool) ?? true,
            children: children)
    }

    private func menuEntries(of container: AXUIElement) -> [AXUIElement] {
        childElements(of: container).flatMap { child in
            textAttribute(child, kAXRoleAttribute) == kAXMenuRole as String ? childElements(of: child) : [child]
        }
    }

    private func childElements(of element: AXUIElement) -> [AXUIElement] {
        (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    private func actionNames(of element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    private func frame(of element: AXUIElement) -> Frame {
        guard let position = pointValue(attribute(element, kAXPositionAttribute)),
            let size = sizeValue(attribute(element, kAXSizeAttribute))
        else { return .zero }
        return Frame(x: position.x, y: position.y, width: size.width, height: size.height)
    }

    private func pointValue(_ reference: CFTypeRef?) -> CGPoint? {
        var point = CGPoint.zero
        return axValue(reference, type: .cgPoint, into: &point) ? point : nil
    }

    private func sizeValue(_ reference: CFTypeRef?) -> CGSize? {
        var size = CGSize.zero
        return axValue(reference, type: .cgSize, into: &size) ? size : nil
    }

    private func axValue(_ reference: CFTypeRef?, type: AXValueType, into storage: UnsafeMutableRawPointer) -> Bool {
        guard let reference, CFGetTypeID(reference) == AXValueGetTypeID() else { return false }
        return AXValueGetValue(unsafeDowncast(reference, to: AXValue.self), type, storage)
    }

    private func valueText(of element: AXUIElement) -> String? {
        let value = attribute(element, kAXValueAttribute)
        if let text = value as? String { return text.isEmpty ? nil : text }
        return (value as? NSNumber)?.stringValue
    }

    private func textAttribute(_ element: AXUIElement, _ name: String) -> String? {
        guard let text = attribute(element, name) as? String, !text.isEmpty else { return nil }
        return text
    }

    private func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}
