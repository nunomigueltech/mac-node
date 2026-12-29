import AppKit

/// One UIKit view or accessibility element of a Mac Catalyst app, answering the questions that the tree and the
/// pointer ask an AppKit element. Its frame is where the picture shows it, on the screen.
@MainActor
final class UIKitElement: NSObject {
    private let object: NSObject
    private let traits: UInt64
    @objc private(set) var accessibilityRole = "AXGroup"
    @objc private(set) var accessibilityIdentifier: String?
    @objc private(set) var accessibilityLabel: String?
    @objc private(set) var accessibilityValue: String?
    @objc private(set) var accessibilityPlaceholderValue: String?
    @objc private(set) var accessibilityFrame = NSRect.zero
    @objc private(set) var isAccessibilityEnabled = true
    @objc private(set) var accessibilityChildren: [UIKitElement] = []
    @objc private(set) weak var accessibilityParent: NSObject?
    @objc var isAccessibilitySelected: Bool { traits & Trait.selected != 0 }
    @objc var isAccessibilityFocused: Bool { Self.value("isFirstResponder", object) as? Bool ?? false }

    /// `UIAccessibilityTraits`, whose names the harness cannot import.
    private enum Trait {
        static let button: UInt64 = 1 << 0, link: UInt64 = 1 << 1, image: UInt64 = 1 << 2, selected: UInt64 = 1 << 3
        static let staticText: UInt64 = 1 << 6, notEnabled: UInt64 = 1 << 8, searchField: UInt64 = 1 << 10
        static let adjustable: UInt64 = 1 << 12, header: UInt64 = 1 << 16
    }

    private init(_ object: NSObject) {
        self.object = object
        traits = (Self.value("accessibilityTraits", object) as? NSNumber)?.uint64Value ?? 0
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
        let views = value("subviews", uiWindow) as? [NSObject] ?? []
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

    /// Scrolls the scroll views around the element until it shows, as XCUITest does before a click.
    func reveal() {
        let selector = NSSelectorFromString("scrollRectToVisible:animated:")
        typealias Reveal = @convention(c) (AnyObject, Selector, CGRect, Bool) -> Void
        var parent = accessibilityParent
        while let container = parent as? UIKitElement {
            parent = container.accessibilityParent
            let centre = NSPoint(x: accessibilityFrame.midX, y: accessibilityFrame.midY)
            guard container.accessibilityRole == "AXScrollArea", container.object.responds(to: selector),
                !container.accessibilityFrame.contains(centre)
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

    /// Where each scroll view of `window` is scrolled to.
    static func scrollOffsets(in window: NSWindow) -> [NSPoint] {
        func offsets(of view: NSObject) -> [NSPoint] {
            let own = isKind(view, "UIScrollView") ? [(value("contentOffset", view) as? NSValue)?.pointValue ?? .zero] : []
            return own + (value("subviews", view) as? [NSObject] ?? []).flatMap(offsets)
        }
        return UIKitApp.windows(in: window).flatMap(offsets)
    }

    private static func value(_ key: String, _ object: NSObject) -> Any? {
        object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil
    }

    private static func isKind(_ object: NSObject, _ className: String) -> Bool {
        NSClassFromString(className).map { object.isKind(of: $0) } ?? false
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
                !(value("accessibilityElementsHidden", object) as? Bool ?? false),
                !(value("isHidden", object) as? Bool ?? false),
                (value("alpha", object) as? Double ?? 1) >= 0.01
            else { return [] }
            let element = UIKitElement(object)
            describe(element)
            // UIKit lists a navigation bar's button again as the views that draw it.
            guard !buttons.contains(where: element.repeats) else { return [] }
            if element.accessibilityRole == "AXButton" { buttons.append(element) }
            let isScrollArea = isKind(object, "UIScrollView") && !isKind(object, "UITextView")
            if isScrollArea { element.accessibilityRole = "AXScrollArea" }
            let saysSomething = isScrollArea || (value("isAccessibilityElement", object) as? Bool ?? false)
                || isKind(object, "UIControl") || isKind(object, "UITextView")
                || element.accessibilityIdentifier?.isEmpty == false || element.accessibilityLabel?.isEmpty == false
            let container = saysSomething ? element : parent
            let children = Self.children(of: object).flatMap { elements(of: $0, parent: container, depth: depth + 1) }
            guard saysSomething else { return children }
            element.accessibilityParent = parent
            element.accessibilityChildren = children
            return [element]
        }

        private static func children(of object: NSObject) -> [NSObject] {
            var found = value("accessibilityElements", object) as? [NSObject] ?? []
            let atIndex = NSSelectorFromString("accessibilityElementAtIndex:")
            // NSNotFound, a huge number, says that the object keeps no indexed list.
            let count = value("accessibilityElementCount", object) as? Int ?? 0
            if found.isEmpty, object.responds(to: atIndex), count > 0, count < maximumIndexedElements {
                typealias At = @convention(c) (AnyObject, Selector, Int) -> Unmanaged<AnyObject>?
                let at = unsafeBitCast(object.method(for: atIndex), to: At.self)
                found = (0..<count).compactMap { at(object, atIndex, $0)?.takeUnretainedValue() as? NSObject }
            }
            found += value("automationElements", object) as? [NSObject] ?? []
            return found + (value("subviews", object) as? [NSObject] ?? [])
        }

        private func describe(_ element: UIKitElement) {
            let object = element.object, traits = element.traits
            let isTextField = isKind(object, "UITextField"), isTextView = isKind(object, "UITextView")
            element.accessibilityRole = isTextField || traits & Trait.searchField != 0 ? "AXTextField"
                : isTextView ? "AXTextArea"
                : isKind(object, "UISwitch") ? "AXCheckBox"
                : traits & Trait.button != 0 ? "AXButton"
                : traits & Trait.link != 0 ? "AXLink"
                : traits & Trait.header != 0 ? "AXHeading"
                : traits & Trait.image != 0 ? "AXImage"
                : traits & Trait.adjustable != 0 ? "AXSlider"
                : traits & Trait.staticText != 0 ? "AXStaticText" : "AXGroup"
            element.accessibilityIdentifier = value("accessibilityIdentifier", object) as? String
            element.accessibilityLabel = value("accessibilityLabel", object) as? String
            element.accessibilityValue = isTextField || isTextView
                ? value("text", object) as? String : value("accessibilityValue", object) as? String
            if isTextField { element.accessibilityPlaceholderValue = value("placeholder", object) as? String }
            element.isAccessibilityEnabled = traits & Trait.notEnabled == 0
                && (value("isEnabled", object) as? Bool ?? true)
            element.accessibilityFrame = screenFrame(of: object)
        }

        private func screenFrame(of object: NSObject) -> NSRect {
            let convert = NSSelectorFromString("convertRect:toView:")
            let inWindow: CGRect
            if object.responds(to: convert) {
                typealias Convert = @convention(c) (AnyObject, Selector, CGRect, AnyObject?) -> CGRect
                inWindow = unsafeBitCast(object.method(for: convert), to: Convert.self)(
                    object, convert, UIKitApp.bounds(of: object), nil)
            } else {
                // Under Catalyst an element's screen coordinates are those of its own window.
                inWindow = (value("accessibilityFrame", object) as? NSValue)?.rectValue ?? .zero
            }
            let bounds = UIKitApp.bounds(of: uiWindow)
            guard bounds.width > 0, bounds.height > 0 else { return .zero }
            let scaleX = window.frame.width / bounds.width, scaleY = window.frame.height / bounds.height
            return NSRect(
                x: window.frame.minX + inWindow.minX * scaleX, y: window.frame.maxY - inWindow.maxY * scaleY,
                width: inWindow.width * scaleX, height: inWindow.height * scaleY)
        }
    }
}
