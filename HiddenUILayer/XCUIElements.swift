import AppKit
import LiveCopyCore
import UICore
import XCDriverCore
import XCTest

/// Where a test's own code made a query or an element, which a failing read of a property names: a property cannot
/// take the caller's file and line. The layer's own file where no call of the test's gave them, which a failure does
/// not name; XCTest crashes on an empty one.
struct TestSourceOrigin {
    var file: StaticString = #filePath
    var line: UInt = 0
}

class XCUIElementTypeQueryProvider: NSObject {
    var app: XCUIApplication { fatalError("no application") }
    var baseSteps: [HiddenQueryStep] { [] }

    var origin: TestSourceOrigin { TestSourceOrigin() }

    private func query(_ type: XCUIElement.ElementType) -> XCUIElementQuery {
        XCUIElementQuery(app, baseSteps + [.descendants(type)], origin)
    }
    func descendants(
        matching type: XCUIElement.ElementType, file: StaticString = #filePath, line: UInt = #line
    ) -> XCUIElementQuery {
        XCUIElementQuery(app, baseSteps + [.descendants(type)], TestSourceOrigin(file: file, line: line))
    }
    var buttons: XCUIElementQuery { query(.button) }
    var textFields: XCUIElementQuery { query(.textField) }
    var textViews: XCUIElementQuery { query(.textView) }
    var staticTexts: XCUIElementQuery { query(.staticText) }
    var windows: XCUIElementQuery { query(.window) }
    var sheets: XCUIElementQuery { query(.sheet) }
    var popovers: XCUIElementQuery { query(.popover) }
    var groups: XCUIElementQuery { query(.group) }
    var scrollViews: XCUIElementQuery { query(.scrollView) }
    var menuItems: XCUIElementQuery { query(.menuItem) }
    var menuBars: XCUIElementQuery { query(.menuBar) }
    var menuBarItems: XCUIElementQuery { query(.menuBarItem) }
    var menus: XCUIElementQuery { query(.menu) }
    var menuButtons: XCUIElementQuery { query(.menuButton) }
    var tabs: XCUIElementQuery { query(.tab) }
    var dialogs: XCUIElementQuery { query(.dialog) }
    var alerts: XCUIElementQuery { query(.alert) }
    var checkBoxes: XCUIElementQuery { query(.checkBox) }
    var radioButtons: XCUIElementQuery { query(.radioButton) }
    var switches: XCUIElementQuery { query(.switch) }
    var sliders: XCUIElementQuery { query(.slider) }
    var toolbars: XCUIElementQuery { query(.toolbar) }
    var outlineRows: XCUIElementQuery { query(.outlineRow) }
}

final class XCUIElementQuery: XCUIElementTypeQueryProvider {
    let owner: XCUIApplication
    let steps: [HiddenQueryStep]
    private let madeAt: TestSourceOrigin
    init(_ owner: XCUIApplication, _ steps: [HiddenQueryStep], _ madeAt: TestSourceOrigin) {
        self.owner = owner
        self.steps = steps
        self.madeAt = madeAt
    }
    override var origin: TestSourceOrigin { madeAt }
    override var app: XCUIApplication { owner }
    override var baseSteps: [HiddenQueryStep] { steps }

    private func adding(_ step: HiddenQueryStep) -> XCUIElementQuery { XCUIElementQuery(owner, steps + [step], origin) }
    func matching(identifier: String) -> XCUIElementQuery { adding(.named(identifier)) }
    func matching(_ predicate: NSPredicate) -> XCUIElementQuery { adding(.predicate(predicate)) }
    func containing(_ type: XCUIElement.ElementType, identifier: String) -> XCUIElementQuery {
        adding(.containing(type, identifier))
    }
    func containing(_ predicate: NSPredicate) -> XCUIElementQuery { adding(.containingMatch(predicate)) }
    subscript(_ name: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        XCUIElement(owner, steps + [.named(name)], pick: nil, TestSourceOrigin(file: file, line: line))
    }
    var firstMatch: XCUIElement { XCUIElement(owner, steps, pick: 0, origin) }
    func element(boundBy index: Int, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        XCUIElement(owner, steps, pick: index, TestSourceOrigin(file: file, line: line))
    }
    var element: XCUIElement { XCUIElement(owner, steps, pick: nil, origin) }
    @objc var count: Int { owner.look(steps, from: origin).found.count }
    var allElementsBoundByIndex: [XCUIElement] { (0..<count).map { element(boundBy: $0) } }
}

/// XCUITest gives the value of a slider, a switch or a box to tick as a number; the copy's tree has it as text.
func exposedValue(_ node: HiddenElementNode) -> Any {
    let numericTypes: [XCUIElement.ElementType] = [.slider, .checkBox, .switch, .radioButton]
    if numericTypes.contains(node.type), let number = Int(node.value) { return NSNumber(value: number) }
    if numericTypes.contains(node.type), let number = Double(node.value) { return NSNumber(value: number) }
    return node.value
}

final class XCUIElementSnapshot {
    let identifier: String, label: String, title: String
    let value: Any?
    let elementType: XCUIElement.ElementType
    let frame: CGRect
    let isEnabled: Bool, isSelected: Bool
    let children: [XCUIElementSnapshot]
    init(_ nodes: [HiddenElementNode], _ index: Int) {
        let node = nodes[index]
        identifier = node.identifier
        label = node.label
        title = node.title
        value = exposedValue(node)
        elementType = node.type
        frame = node.frame
        isEnabled = node.enabled
        isSelected = node.selected
        children = node.children.map { XCUIElementSnapshot(nodes, $0) }
    }
}

// MARK: - elements

struct XCUIKeyboardKey {
    let name: String
    static let `return` = XCUIKeyboardKey(name: "return")
    static let escape = XCUIKeyboardKey(name: "escape")
    static let tab = XCUIKeyboardKey(name: "tab")
    static let delete = XCUIKeyboardKey(name: "delete")
    static let leftArrow = XCUIKeyboardKey(name: "left")
    static let rightArrow = XCUIKeyboardKey(name: "right")
    static let upArrow = XCUIKeyboardKey(name: "up")
    static let downArrow = XCUIKeyboardKey(name: "down")
    static let space = XCUIKeyboardKey(name: "space")
}

class XCUIElement: XCUIElementTypeQueryProvider, XCUIScreenshotProviding {
    struct KeyModifierFlags: OptionSet {
        let rawValue: UInt
        static let shift = KeyModifierFlags(rawValue: 1)
        static let control = KeyModifierFlags(rawValue: 2)
        static let option = KeyModifierFlags(rawValue: 4)
        static let command = KeyModifierFlags(rawValue: 8)
        static let function = KeyModifierFlags(rawValue: 16)

        var names: [String] {
            [(Self.command, "cmd"), (.shift, "shift"), (.option, "option"), (.control, "control")]
                .filter { contains($0.0) }.map(\.1)
        }
    }

    enum ElementType: UInt {
        case any, other, application, group, window, sheet, drawer, alert, dialog, button, radioButton, radioGroup,
            checkBox, disclosureTriangle, popUpButton, comboBox, menuButton, toolbarButton, popover, keyboard, key,
            navigationBar, tabBar, tabGroup, toolbar, statusBar, table, tableRow, tableColumn, outline, outlineRow,
            browser, collectionView, slider, pageIndicator, progressIndicator, activityIndicator, segmentedControl,
            picker, pickerWheel, `switch`, toggle, link, image, icon, searchField, scrollView, scrollBar, staticText,
            textField, secureTextField, datePicker, textView, menu, menuItem, menuBar, menuBarItem, map, webView,
            incrementArrow, decrementArrow, timeline, ratingIndicator, valueIndicator, splitGroup, splitter,
            relevanceIndicator, colorWell, helpTag, matte, dockItem, ruler, rulerMarker, grid, levelIndicator, cell,
            layoutArea, layoutItem, handle, stepper, tab, touchBar, statusItem
    }

    let owner: XCUIApplication?
    let steps: [HiddenQueryStep]
    let pick: Int?
    private let madeAt: TestSourceOrigin
    override var origin: TestSourceOrigin { madeAt }
    init(_ owner: XCUIApplication?, _ steps: [HiddenQueryStep], pick: Int?, _ madeAt: TestSourceOrigin = TestSourceOrigin()) {
        self.madeAt = madeAt
        self.owner = owner
        self.steps = steps
        self.pick = pick
    }
    override var app: XCUIApplication { owner! }
    override var baseSteps: [HiddenQueryStep] { steps + (pick.map { [.pick($0)] } ?? []) }
    var firstMatch: XCUIElement { XCUIElement(owner, steps, pick: pick ?? 0, origin) }

    private var path: String { baseSteps.map { "\($0)" }.joined(separator: " > ") }
    override var description: String { path }
    override var debugDescription: String { path }

    /// Looks until `isFound` holds or the time is up, and says which.
    fileprivate func wait(upTo timeout: TimeInterval, until isFound: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !isFound() {
            if Date() >= deadline { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return true
    }

    /// As XCUITest, a read of one element fails when several match the query for it.
    private func checkIsOnlyMatch(_ nodes: [HiddenElementNode], _ found: [Int], file: StaticString, line: UInt) {
        guard pick == nil, found.count > 1 else { return }
        XCTFail("\(found.count) elements match \(path): \(found.prefix(4).map { nodes[$0].description })", file: file, line: line)
    }

    /// The first match as it is now, without waiting.
    private func currentMatch() -> HiddenElementNode? {
        let (nodes, found) = app.look(baseSteps, from: origin)
        checkIsOnlyMatch(nodes, found, file: origin.file, line: origin.line)
        return found.first.map { nodes[$0] }
    }

    /// Reads wait for the element, then fail, as XCUITest does.
    private func existing(file: StaticString, line: UInt) -> (nodes: [HiddenElementNode], index: Int)? {
        var nodes: [HiddenElementNode] = []
        var found: [Int] = []
        let isThere = wait(upTo: 5) {
            (nodes, found) = app.look(baseSteps, from: origin)
            return !found.isEmpty
        }
        guard isThere, let first = found.first else {
            let isInMenuBar = baseSteps.contains(where: \.needsMenuBar)
            let advice = isInMenuBar
                ? ". A hidden copy's menu bar lacks the items that macOS adds for an app on screen. \(HiddenTestReport.useKindUI)"
                : ""
            XCTFail("No matches found for \(path)\(advice)", file: file, line: line)
            return nil
        }
        checkIsOnlyMatch(nodes, found, file: file, line: line)
        return (nodes, first)
    }

    private func read() -> HiddenElementNode {
        existing(file: origin.file, line: origin.line).map { $0.nodes[$0.index] } ?? HiddenElementNode()
    }

    @objc var exists: Bool { !app.look(baseSteps, from: origin).found.isEmpty }
    @objc var identifier: String { read().identifier }
    @objc var label: String { read().label }
    @objc var title: String { read().title }
    @objc var value: Any? { exposedValue(read()) }
    @objc var hasKeyboardFocus: Bool { currentMatch()?.focused ?? false }
    @objc var isEnabled: Bool { read().enabled }
    @objc var isSelected: Bool { read().selected }
    @objc var isHittable: Bool {
        guard let node = currentMatch() else { return false }
        guard let hittable = node.hittable else {
            HiddenTestRun.failUnsupported("isHittable of \(node.description)")
            return false
        }
        return hittable
    }
    var frame: CGRect { read().frame }
    var elementType: ElementType { read().type }

    func snapshot() throws -> XCUIElementSnapshot {
        guard let found = existing(file: origin.file, line: origin.line) else { throw NSError(domain: "hidden-ui", code: 1) }
        return XCUIElementSnapshot(found.nodes, found.index)
    }

    func waitForExistence(timeout: TimeInterval) -> Bool { wait(upTo: timeout) { exists } }

    func waitForNonExistence(timeout: TimeInterval) -> Bool { wait(upTo: timeout) { !exists } }

    /// Acts only when two looks 50 ms apart find the element in the same place.
    private func settled(file: StaticString, line: UInt) -> HiddenElementNode? {
        guard var found = existing(file: file, line: line) else { return nil }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            guard let next = existing(file: file, line: line) else { return nil }
            let isStill = next.nodes[next.index].frame == found.nodes[found.index].frame
            found = next
            if isStill { break }
        }
        return found.nodes[found.index]
    }

    func click(file: StaticString = #filePath, line: UInt = #line) {
        guard let node = settled(file: file, line: line) else { return }
        app.copy?.click(node, file: file, line: line)
    }

    func rightClick(file: StaticString = #filePath, line: UInt = #line) {
        guard let node = settled(file: file, line: line) else { return }
        app.copy?.click(node, button: .right, file: file, line: line)
    }

    func hover(file: StaticString = #filePath, line: UInt = #line) {
        guard let node = settled(file: file, line: line) else { return }
        app.copy?.hover(node, file: file, line: line)
    }

    func click(forDuration duration: TimeInterval, thenDragTo target: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let middle = CGVector(dx: 0.5, dy: 0.5)
        coordinate(withNormalizedOffset: middle).click(
            forDuration: duration, thenDragTo: target.coordinate(withNormalizedOffset: middle), file: file, line: line)
    }

    func scroll(byDeltaX deltaX: CGFloat, deltaY: CGFloat, file: StaticString = #filePath, line: UInt = #line) {
        guard let node = settled(file: file, line: line) else { return }
        app.copy?.scroll(node, deltaX: deltaX, deltaY: deltaY, file: file, line: line)
    }

    /// XCUITest refuses to type into an element that does not have the keyboard.
    private func hasKeyboardToType(file: StaticString, line: UInt) -> Bool {
        guard self !== app else { return true }
        guard let found = existing(file: file, line: line) else { return false }
        func isFocused(_ index: Int) -> Bool {
            found.nodes[index].focused || found.nodes[index].children.contains(where: isFocused)
        }
        guard isFocused(found.index) else {
            XCTFail("Neither element nor any descendant has keyboard focus: \(path)", file: file, line: line)
            return false
        }
        return true
    }

    private func typingCopy(file: StaticString, line: UInt) -> HiddenCopy? {
        guard let copy = app.copy else {
            XCTFail("Keys are typed before a hidden copy was launched", file: file, line: line)
            return nil
        }
        return hasKeyboardToType(file: file, line: line) ? copy : nil
    }

    func typeText(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        typingCopy(file: file, line: line)?.type(text, file: file, line: line)
    }

    func typeKey(_ key: XCUIKeyboardKey, modifierFlags: KeyModifierFlags, file: StaticString = #filePath, line: UInt = #line) {
        typeKey(key.name, modifierFlags: modifierFlags, file: file, line: line)
    }

    func typeKey(_ key: String, modifierFlags: KeyModifierFlags, file: StaticString = #filePath, line: UInt = #line) {
        typingCopy(file: file, line: line)?.key(key, modifierFlags, file: file, line: line)
    }

    /// The whole picture of the copy, also for one element.
    func screenshot() -> XCUIScreenshot { XCUIScreenshot(pngRepresentation: app.copy?.picture() ?? Data()) }

    func coordinate(withNormalizedOffset offset: CGVector) -> XCUICoordinate {
        XCUICoordinate(element: self, normalized: offset, extra: .zero)
    }
}

struct XCUIGestureVelocity { static let `default` = Self(), slow = Self(), fast = Self() }

final class XCUICoordinate {
    private let element: XCUIElement
    private let normalized: CGVector, extra: CGVector
    init(element: XCUIElement, normalized: CGVector, extra: CGVector) {
        self.element = element
        self.normalized = normalized
        self.extra = extra
    }
    func withOffset(_ offset: CGVector) -> XCUICoordinate {
        XCUICoordinate(element: element, normalized: normalized, extra: CGVector(dx: extra.dx + offset.dx, dy: extra.dy + offset.dy))
    }
    private var point: CGPoint {
        let frame = element.frame
        return CGPoint(
            x: frame.minX + frame.width * normalized.dx + extra.dx, y: frame.minY + frame.height * normalized.dy + extra.dy)
    }
    func hover(file: StaticString = #filePath, line: UInt = #line) {
        element.app.copy?.hover(point, file: file, line: line)
    }
    func click(file: StaticString = #filePath, line: UInt = #line) {
        element.app.copy?.click(at: point, file: file, line: line)
    }
    /// A trackpad press, which a hidden copy has no way to make.
    func press(
        forDuration: TimeInterval, thenDragTo target: XCUICoordinate, withVelocity: XCUIGestureVelocity = .default,
        thenHoldForDuration: TimeInterval, file: StaticString = #filePath, line: UInt = #line
    ) {
        HiddenTestRun.failUnsupported("press(forDuration:thenDragTo:)", file: file, line: line)
    }
    func click(forDuration: TimeInterval, thenDragTo target: XCUICoordinate, file: StaticString = #filePath, line: UInt = #line) {
        element.app.copy?.drag(from: point, to: target.point, file: file, line: line)
    }
}

final class XCUIApplication: XCUIElement {
    enum State { case notRunning, runningForeground }

    var launchArguments: [String] = []
    var copy: HiddenCopy?
    init() { super.init(nil, [], pick: nil) }
    override var app: XCUIApplication { self }

    var state: State { copy?.isRunning == true ? .runningForeground : .notRunning }

    func wait(for state: State, timeout: TimeInterval) -> Bool { wait(upTo: timeout) { self.state == state } }

    /// As XCUITest, a launch ends the app that runs already.
    func launch() {
        HiddenTestRun.finishCopies()
        do {
            copy = try HiddenCopy(launchArguments: launchArguments)
            HiddenTestRun.apps.append(self)
        } catch {
            XCTFail("The hidden copy did not start: \(error)")
        }
    }

    func look(_ steps: [HiddenQueryStep], from origin: TestSourceOrigin) -> (nodes: [HiddenElementNode], found: [Int]) {
        guard let copy else { return ([], []) }
        for type in steps.compactMap(\.elementType) where !HiddenElementTypes.supported.contains(type) {
            HiddenTestRun.failUnsupported("a query for elements of type \(type)", file: origin.file, line: origin.line)
        }
        let nodes = copy.tree(withMenuBar: steps.contains(where: \.needsMenuBar))
        return (nodes, evaluate(steps, nodes))
    }

    /// Apple's audit, run by the copy on itself. As in XCUITest, each finding that `handler` does not let through
    /// fails the test.
    func performAccessibilityAudit(
        for types: XCUIAccessibilityAuditType = .all, file: StaticString = #filePath, line: UInt = #line,
        _ handler: ((XCUIAccessibilityAuditIssue) throws -> Bool)? = nil
    ) throws {
        guard let copy else { return XCTFail("The audit runs before a hidden copy was launched", file: file, line: line) }
        for finding in copy.audit(types.engineNames, file: file, line: line) ?? [] {
            let element = finding.frame.flatMap { self.element(at: $0, identifier: finding.identifier, of: finding.type) }
            // A test's handler may let a finding without an element through, so one whose element is lost fails here.
            if element == nil, finding.frame != nil, finding.type != XCUIAccessibilityAuditType.parentChildName {
                XCTFail("No element of the tree for the audit finding \(finding)", file: file, line: line)
            }
            let issue = XCUIAccessibilityAuditIssue(finding, element: element)
            if try handler?(issue) != true {
                XCTFail("\(issue.compactDescription): \(issue.detailedDescription)", file: file, line: line)
            }
        }
    }

    /// The element of a finding, found by its frame and identifier.
    private func element(at frame: Frame, identifier: String, of type: String) -> XCUIElement? {
        // As under XCUITest, a parent/child finding names no element.
        if type == XCUIAccessibilityAuditType.parentChildName { return nil }
        let isIt = NSPredicate { object, _ in
            guard let node = (object as? NodeProxy)?.node else { return false }
            return isSameFrame(node.frame, frame) && node.identifier == identifier
        }
        // Of elements with one frame, as a window and its root view, the engine means the inner one.
        return XCUIElementQuery(self, [.descendants(.any), .predicate(isIt)], TestSourceOrigin()).allElementsBoundByIndex.last
    }
}

/// Whether the engine's frame and the tree's are one place; they round differently.
func isSameFrame(_ frame: CGRect, _ engine: Frame) -> Bool {
    abs(frame.minX - engine.x) <= 1 && abs(frame.minY - engine.y) <= 1
        && abs(frame.width - engine.width) <= 1 && abs(frame.height - engine.height) <= 1
}

// MARK: - the rest of XCUITest that the files name

/// The audit types of XCUITest, with its raw values.
struct XCUIAccessibilityAuditType: OptionSet {
    let rawValue: UInt64
    static let contrast = Self(rawValue: 1 << 0), elementDetection = Self(rawValue: 1 << 1),
        hitRegion = Self(rawValue: 1 << 2), sufficientElementDescription = Self(rawValue: 1 << 3),
        dynamicType = Self(rawValue: 1 << 16), action = Self(rawValue: 1 << 32), parentChild = Self(rawValue: 1 << 33)
    static let all = Self(rawValue: ~0)

    /// The engine's names of the types that macOS audits.
    private static let names: [(type: Self, name: String)] = [
        (.contrast, "testTypeContrast"), (.elementDetection, "testTypeElementDetection"),
        (.hitRegion, "testTypeHitRegion"), (.sufficientElementDescription, "testTypeSufficientElementDescription"),
        (.action, "testTypeAction"), (.parentChild, parentChildName),
    ]
    static let parentChildName = "testTypeParentChild"

    var engineNames: [String] { Self.names.filter { contains($0.type) }.map(\.name) }

    /// The type of one of the engine's names; no type for a name XCUITest does not have.
    init(engineName: String) { self = Self.names.first { $0.name == engineName }?.type ?? [] }

    init(rawValue: UInt64) { self.rawValue = rawValue }
}

struct XCUIAccessibilityAuditIssue {
    let auditType: XCUIAccessibilityAuditType
    let element: XCUIElement?
    let compactDescription: String
    let detailedDescription: String

    init(_ finding: AuditFinding, element: XCUIElement?) {
        auditType = XCUIAccessibilityAuditType(engineName: finding.type)
        self.element = element
        compactDescription = finding.summary
        detailedDescription = finding.details
    }
}

struct XCUIScreenshot { let pngRepresentation: Data }
protocol XCUIScreenshotProviding { func screenshot() -> XCUIScreenshot }

final class XCUIScreen: XCUIScreenshotProviding {
    static let main = XCUIScreen()
    func screenshot() -> XCUIScreenshot { HiddenTestRun.apps.last?.screenshot() ?? XCUIScreenshot(pngRepresentation: Data()) }
}

extension XCTAttachment {
    convenience init(screenshot: XCUIScreenshot) {
        self.init(data: screenshot.pngRepresentation, uniformTypeIdentifier: "public.png")
    }
}

let XCUIIdentifierCloseWindow = "_XCUI:CloseWindow"

/// Stands in for AppKit's pasteboard in the test files: the Mac's clipboard is never touched. What a test puts
/// there goes to the board that the copy under test reads as its general one.
final class NSPasteboard {
    static let general = NSPasteboard()

    private var copyBoard: AppKit.NSPasteboard? {
        guard let copy = HiddenTestRun.apps.last?.copy else {
            XCTFail("The pasteboard is used before a hidden copy runs")
            return nil
        }
        return AppKit.NSPasteboard(name: .init("harness.clipboard.\(copy.processID)"))
    }

    @discardableResult
    func clearContents() -> Int { copyBoard?.clearContents() ?? 0 }

    @discardableResult
    func setString(_ string: String, forType type: AppKit.NSPasteboard.PasteboardType) -> Bool {
        copyBoard?.setString(string, forType: type) ?? false
    }
}
