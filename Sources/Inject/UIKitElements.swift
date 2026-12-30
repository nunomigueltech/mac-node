import AppKit

/// One UIKit view or accessibility element of a Mac Catalyst app, answering the questions that the tree and the
/// pointer ask an AppKit element. Its frame is where the picture shows it, on the screen.
@MainActor
final class UIKitElement: NSObject {
    private let object: NSObject
    /// The window on the screen, and the UIKit window in it that holds the object.
    private let window: NSWindow
    private let uiWindow: NSObject
    private let traits: UInt64
    @objc private(set) var accessibilityRole = "AXGroup"
    @objc private(set) var accessibilityIdentifier: String?
    @objc private(set) var accessibilityLabel: String?
    @objc private(set) var accessibilityValue: String?
    @objc private(set) var accessibilityPlaceholderValue: String?
    /// Asked each time: a scroll moves the object.
    @objc var accessibilityFrame: NSRect { Self.screenFrame(of: object, in: uiWindow, on: window) }
    @objc private(set) var isAccessibilityEnabled = true
    @objc private(set) var accessibilityChildren: [UIKitElement] = []
    @objc private(set) weak var accessibilityParent: NSObject?
    @objc var isAccessibilitySelected: Bool { traits & Trait.selected != 0 }
    @objc var isAccessibilityFocused: Bool { Call.value("isFirstResponder", object) as? Bool ?? false }

    /// `UIAccessibilityTraits`, whose names the harness cannot import.
    private enum Trait {
        static let button: UInt64 = 1 << 0, link: UInt64 = 1 << 1, image: UInt64 = 1 << 2, selected: UInt64 = 1 << 3
        static let staticText: UInt64 = 1 << 6, notEnabled: UInt64 = 1 << 8, searchField: UInt64 = 1 << 10
        static let adjustable: UInt64 = 1 << 12, header: UInt64 = 1 << 16
    }

    private init(_ object: NSObject, in uiWindow: NSObject, on window: NSWindow) {
        self.object = object
        self.uiWindow = uiWindow
        self.window = window
        traits = (Call.value("accessibilityTraits", object) as? NSNumber)?.uint64Value ?? 0
        super.init()
    }

    /// The elements of what `window` shows, or nil when it shows nothing of UIKit's. A window behind a sheet has
    /// none: iOS hides what a sheet covers.
    static func elements(in window: NSWindow) -> [UIKitElement]? {
        let shown = UIKitApp.windows(in: window)
        guard !shown.isEmpty else { return nil }
        guard window.attachedSheet == nil else { return [] }
        var walk = Walk(window: window)
        return shown.flatMap { uiWindow in
            walk.uiWindow = uiWindow
            return topViews(of: uiWindow).flatMap { walk.elements(of: $0, parent: window, depth: 0) }
        }
    }

    /// A screen presented inside its window covers the rest of it; its view is then in the window's last one.
    private static func topViews(of uiWindow: NSObject) -> [NSObject] {
        let views = Call.value("subviews", uiWindow) as? [NSObject] ?? []
        let presented = Call.object(uiWindow, "rootViewController").flatMap { Call.object($0, "presentedViewController") }
        let presentedView = presented.flatMap { Call.object($0, "viewIfLoaded") }
        let isCovered = presentedView.flatMap { Call.object($0, "window") } === uiWindow
        return isCovered ? views.suffix(1) : views
    }

    /// Whether this says what `button` says, within its frame.
    private func repeats(_ button: UIKitElement) -> Bool {
        let name = accessibilityIdentifier ?? accessibilityLabel
        return name != nil && name == (accessibilityIdentifier == nil ? button.accessibilityLabel : button.accessibilityIdentifier)
            && button.accessibilityFrame.insetBy(dx: -1, dy: -1).contains(accessibilityFrame)
    }

    /// The elements of the scroll views around this one, the innermost first.
    private var scrollAreas: [UIKitElement] {
        sequence(first: self, next: { $0.accessibilityParent as? UIKitElement }).dropFirst()
            .filter { $0.accessibilityRole == "AXScrollArea" }
    }

    /// The part of a scroll view, on the screen, that its adjusted content inset leaves clear of the bars over it.
    private var clearArea: NSRect {
        let selector = NSSelectorFromString("adjustedContentInset")
        let frame = accessibilityFrame, width = UIKitApp.bounds(of: object).width
        guard object.responds(to: selector), width > 0 else { return frame }
        typealias Inset = @convention(c) (AnyObject, Selector) -> NSEdgeInsets
        let inset = unsafeBitCast(object.method(for: selector), to: Inset.self)(object, selector)
        let scale = frame.width / width
        return NSRect(
            x: frame.minX + inset.left * scale, y: frame.minY + inset.bottom * scale,
            width: frame.width - (inset.left + inset.right) * scale,
            height: frame.height - (inset.top + inset.bottom) * scale)
    }

    /// Whether a click at `point`, a point of the screen, gets to the element: no bar of a scroll view and no other
    /// view lies over it there.
    func canBeClicked(at point: NSPoint) -> Bool {
        scrollAreas.allSatisfy { $0.clearArea.contains(point) } && isUncovered(at: point)
    }

    /// Scrolls the scroll views around the element until it shows, as XCUITest does before a click.
    func reveal() {
        let selector = NSSelectorFromString("scrollRectToVisible:animated:")
        typealias Reveal = @convention(c) (AnyObject, Selector, CGRect, Bool) -> Void
        for container in scrollAreas {
            // All of it: a click at the very edge of the window does not get to a view.
            guard container.object.responds(to: selector), !container.clearArea.contains(accessibilityFrame)
            else { continue }
            let bounds = UIKitApp.bounds(of: container.object)
            let scale = container.accessibilityFrame.width / max(bounds.width, 1)
            guard scale > 0 else { continue }
            // The element's place in the scroll view's content, which starts at the top left.
            let rect = CGRect(
                x: bounds.minX + (accessibilityFrame.minX - container.accessibilityFrame.minX) / scale,
                y: bounds.minY + (container.accessibilityFrame.maxY - accessibilityFrame.maxY) / scale,
                width: accessibilityFrame.width / scale, height: accessibilityFrame.height / scale)
            unsafeBitCast(container.object.method(for: selector), to: Reveal.self)(
                container.object, selector, rect.insetBy(dx: -8, dy: -8), false)
            flushViews()
        }
    }

    /// Whether no other view lies over the element at `point`, a point of the screen. UIKit's hit test tells; it does
    /// not tell apart what SwiftUI draws in one view.
    private func isUncovered(at point: NSPoint) -> Bool {
        let selector = NSSelectorFromString("hitTest:withEvent:")
        typealias HitTest = @convention(c) (AnyObject, Selector, CGPoint, AnyObject?) -> Unmanaged<AnyObject>?
        let bounds = UIKitApp.bounds(of: uiWindow)
        guard uiWindow.responds(to: selector), window.frame.width > 0, window.frame.height > 0 else { return false }
        let local = CGPoint(
            x: (point.x - window.frame.minX) * bounds.width / window.frame.width,
            y: (window.frame.maxY - point.y) * bounds.height / window.frame.height)
        let hit = unsafeBitCast(uiWindow.method(for: selector), to: HitTest.self)(uiWindow, selector, local, nil)
        guard let view = hit?.takeUnretainedValue() as? NSObject else { return false }
        // An element that is no view lies in the view that contains it.
        let ownView = sequence(first: object, next: { Call.value("accessibilityContainer", $0) as? NSObject })
            .prefix(Self.maximumContainers).first { Call.isKind($0, "UIView") }
        guard let ownView else { return false }
        // A view that takes no touches, as a label, leaves the hit to a view around it.
        return Self.isView(view, inside: ownView) || Self.isView(ownView, inside: view)
    }

    private static let maximumContainers = 60

    private static func isView(_ view: NSObject, inside other: NSObject) -> Bool {
        sequence(first: view, next: { Call.value("superview", $0) as? NSObject }).contains { $0 === other }
    }

    /// Where each scroll view under `point`, a point of the screen, is scrolled to.
    static func scrollOffsets(under point: NSPoint, in window: NSWindow) -> [NSPoint] {
        var offsets: [NSPoint] = []
        func read(_ view: NSObject, in uiWindow: NSObject) {
            if Call.isKind(view, "UIScrollView"), screenFrame(of: view, in: uiWindow, on: window).contains(point) {
                offsets.append((Call.value("contentOffset", view) as? NSValue)?.pointValue ?? .zero)
            }
            for subview in Call.value("subviews", view) as? [NSObject] ?? [] { read(subview, in: uiWindow) }
        }
        for uiWindow in UIKitApp.windows(in: window) {
            for view in topViews(of: uiWindow) { read(view, in: uiWindow) }
        }
        return offsets
    }

    private static func screenFrame(of object: NSObject, in uiWindow: NSObject, on window: NSWindow) -> NSRect {
        let convert = NSSelectorFromString("convertRect:toView:")
        let inWindow: CGRect
        if object.responds(to: convert) {
            typealias Convert = @convention(c) (AnyObject, Selector, CGRect, AnyObject?) -> CGRect
            inWindow = unsafeBitCast(object.method(for: convert), to: Convert.self)(
                object, convert, UIKitApp.bounds(of: object), nil)
        } else {
            // Under Catalyst an element's screen coordinates are those of its own window.
            inWindow = (Call.value("accessibilityFrame", object) as? NSValue)?.rectValue ?? .zero
        }
        let bounds = UIKitApp.bounds(of: uiWindow)
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        let scaleX = window.frame.width / bounds.width, scaleY = window.frame.height / bounds.height
        return NSRect(
            x: window.frame.minX + inWindow.minX * scaleX, y: window.frame.maxY - inWindow.maxY * scaleY,
            width: inWindow.width * scaleX, height: inWindow.height * scaleY)
    }

    @MainActor
    private struct Walk {
        private static let maximumDepth = 60
        private static let maximumIndexedElements = 2000

        /// The window on the screen, and the UIKit window in it that is being read.
        let window: NSWindow
        var uiWindow = NSObject()
        /// An object is listed by several of the ways to its container's children; it is read once.
        private var seen = Set<ObjectIdentifier>()
        /// The buttons read so far, to leave out their repeats.
        private var buttons: [UIKitElement] = []

        init(window: NSWindow) { self.window = window }

        /// The element of `object`, or, for one that says nothing itself, those of its children.
        mutating func elements(of object: NSObject, parent: NSObject, depth: Int) -> [UIKitElement] {
            guard depth < Self.maximumDepth, seen.insert(ObjectIdentifier(object)).inserted,
                !(Call.value("accessibilityElementsHidden", object) as? Bool ?? false),
                !(Call.value("isHidden", object) as? Bool ?? false),
                (Call.value("alpha", object) as? Double ?? 1) >= 0.01
            else { return [] }
            let element = UIKitElement(object, in: uiWindow, on: window)
            describe(element)
            // UIKit lists a navigation bar's button again as the views that draw it.
            guard !buttons.contains(where: element.repeats) else { return [] }
            if element.accessibilityRole == "AXButton" { buttons.append(element) }
            let isScrollArea = Call.isKind(object, "UIScrollView") && !Call.isKind(object, "UITextView")
            if isScrollArea { element.accessibilityRole = "AXScrollArea" }
            let saysSomething = isScrollArea || (Call.value("isAccessibilityElement", object) as? Bool ?? false)
                || Call.isKind(object, "UIControl") || Call.isKind(object, "UITextView")
                || element.accessibilityIdentifier?.isEmpty == false || element.accessibilityLabel?.isEmpty == false
            let container = saysSomething ? element : parent
            let children = Self.children(of: object).flatMap { elements(of: $0, parent: container, depth: depth + 1) }
            guard saysSomething else { return children }
            element.accessibilityParent = parent
            element.accessibilityChildren = children
            return [element]
        }

        private static func children(of object: NSObject) -> [NSObject] {
            var found = Call.value("accessibilityElements", object) as? [NSObject] ?? []
            let atIndex = NSSelectorFromString("accessibilityElementAtIndex:")
            // NSNotFound, a huge number, says that the object keeps no indexed list.
            let count = Call.value("accessibilityElementCount", object) as? Int ?? 0
            if found.isEmpty, object.responds(to: atIndex), count > 0, count < maximumIndexedElements {
                typealias At = @convention(c) (AnyObject, Selector, Int) -> Unmanaged<AnyObject>?
                let at = unsafeBitCast(object.method(for: atIndex), to: At.self)
                found = (0..<count).compactMap { at(object, atIndex, $0)?.takeUnretainedValue() as? NSObject }
            }
            found += Call.value("automationElements", object) as? [NSObject] ?? []
            return found + (Call.value("subviews", object) as? [NSObject] ?? [])
        }

        private func describe(_ element: UIKitElement) {
            let object = element.object, traits = element.traits
            let isTextField = Call.isKind(object, "UITextField"), isTextView = Call.isKind(object, "UITextView")
            element.accessibilityRole = isTextField || traits & Trait.searchField != 0 ? "AXTextField"
                : isTextView ? "AXTextArea"
                : Call.isKind(object, "UISwitch") ? "AXCheckBox"
                : traits & Trait.button != 0 ? "AXButton"
                : traits & Trait.link != 0 ? "AXLink"
                : traits & Trait.header != 0 ? "AXHeading"
                : traits & Trait.image != 0 ? "AXImage"
                : traits & Trait.adjustable != 0 ? "AXSlider"
                : traits & Trait.staticText != 0 ? "AXStaticText" : "AXGroup"
            element.accessibilityIdentifier = Call.value("accessibilityIdentifier", object) as? String
            element.accessibilityLabel = Call.value("accessibilityLabel", object) as? String
            element.accessibilityValue = isTextField || isTextView
                ? Call.value("text", object) as? String : Call.value("accessibilityValue", object) as? String
            if isTextField { element.accessibilityPlaceholderValue = Call.value("placeholder", object) as? String }
            element.isAccessibilityEnabled = traits & Trait.notEnabled == 0
                && (Call.value("isEnabled", object) as? Bool ?? true)
        }
    }
}
