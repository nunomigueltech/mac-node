import AppKit
import LiveCopyCore
import UICore
import XCDriverCore

// MARK: - the tree

struct HiddenElementNode {
    var type = XCUIElement.ElementType.other
    var identifier = "", label = "", title = "", placeholder = ""
    var value = ""
    var enabled = true, selected = false, focused = false
    var hittable: Bool?
    var frame = CGRect.zero
    var children: [Int] = []
    /// The node as the copy lists it, for a click on it; nil for what the layer adds itself.
    var reference: ElementReference?
    /// The menu bar path of an item that the layer added.
    var menuPath: [String] = []

    var description: String { "\(type) id=\(identifier) label=\(label) value=\(value)" }
}

/// The element types that a node of the copy's tree can have, told by its role and, where that tells more, its
/// subrole.
enum HiddenElementTypes {
    private static let byRole: [String: XCUIElement.ElementType] = [
        "AXWindow": .window, "AXSheet": .sheet, "AXPopover": .popover, "AXButton": .button, "AXCheckBox": .checkBox,
        "AXRadioButton": .radioButton, "AXRadioGroup": .radioGroup, "AXTabGroup": .tabGroup, "AXTextField": .textField,
        "AXTextArea": .textView, "AXStaticText": .staticText, "AXHeading": .staticText, "AXGroup": .group,
        "AXScrollArea": .scrollView, "AXMenu": .menu, "AXMenuItem": .menuItem, "AXMenuButton": .menuButton,
        "AXPopUpButton": .popUpButton, "AXImage": .image, "AXToolbar": .toolbar, "AXSlider": .slider,
        "AXScrollBar": .scrollBar, "AXTable": .table, "AXRow": .tableRow, "AXOutline": .outline, "AXCell": .cell,
        "AXLink": .link, "AXComboBox": .comboBox, "AXDisclosureTriangle": .disclosureTriangle,
        "AXProgressIndicator": .progressIndicator, "AXBusyIndicator": .activityIndicator, "AXSplitGroup": .splitGroup,
        "AXSplitter": .splitter, "AXColorWell": .colorWell, "AXLevelIndicator": .levelIndicator,
    ]
    private static let bySubrole: [String: XCUIElement.ElementType] = [
        "AXTabButton": .tab, "AXSwitch": .switch, "AXOutlineRow": .outlineRow, "AXSearchField": .searchField,
        "AXSecureTextField": .secureTextField, "AXDialog": .dialog, "AXSystemDialog": .dialog,
    ]
    /// Those a query can be asked for. No node is an alert, as in XCUITest on macOS 26: an `NSAlert` is listed as
    /// the sheet or dialog that its window is, so `alerts` counts none also while one is open.
    static let supported = Set(byRole.values).union(bySubrole.values)
        .union([.any, .other, .application, .menuBar, .menuBarItem, .alert])

    static func type(role: String, subrole: String?) -> XCUIElement.ElementType {
        subrole.flatMap { bySubrole[$0] } ?? byRole[role] ?? .other
    }
}

/// Whether the copy's picture, which shows `canvas` of the screen, shows the element at `index` where the tree has
/// it. It does for an element that lies wholly inside its window, sheet or popover: beyond that the picture holds
/// something else. Menus and the menu bar are not drawn at their places in the tree.
func isShownInPicture(_ index: Int, of nodes: [HiddenElementNode], showing canvas: CGRect) -> Bool {
    func findPath(from position: Int) -> [HiddenElementNode]? {
        if position == index { return [nodes[position]] }
        for child in nodes[position].children {
            if let rest = findPath(from: child) { return [nodes[position]] + rest }
        }
        return nil
    }
    // Without the application, which is the first node.
    guard let path = findPath(from: 0)?.dropFirst(), let root = path.first, let element = path.last else { return false }
    let notDrawnAtTheirPlace: Set<XCUIElement.ElementType> = [.menuBar, .menuBarItem, .menu, .menuItem]
    guard !path.contains(where: { notDrawnAtTheirPlace.contains($0.type) }) else { return false }
    let window = path.last { [.sheet, .dialog, .popover].contains($0.type) } ?? root
    // Half a point, for frames that are not whole points.
    let shown = window.frame.intersection(canvas).insetBy(dx: -0.5, dy: -0.5)
    return !element.frame.isEmpty && shown.contains(element.frame)
}

/// The part of the picture at `frame`, a frame on the screen, at the picture's own scale.
func cropPicture(_ png: Data, showing canvas: CGRect, to frame: CGRect) -> Data? {
    guard canvas.width > 0, let picture = NSBitmapImageRep(data: png)?.cgImage else { return nil }
    let scale = CGFloat(picture.width) / canvas.width
    let pixels = CGRect(
        x: ((frame.minX - canvas.minX) * scale).rounded(), y: ((frame.minY - canvas.minY) * scale).rounded(),
        width: (frame.width * scale).rounded(), height: (frame.height * scale).rounded())
    return picture.cropping(to: pixels).flatMap {
        NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:])
    }
}

/// Why the answer to a look at the tree cannot be trusted, or nil. A look that failed must not read as "absent".
func findTreeProblem(_ response: DriverResponse) -> String? {
    guard response.exitCode == 0, let roots = response.tree, let facts = response.facts else {
        return response.message ?? "The copy did not answer with its tree (exit \(response.exitCode))"
    }
    let nodeCount = roots.reduce(0) { $0 + $1.flattened().count }
    guard nodeCount == facts.count else {
        return "The copy's tree is cut: \(nodeCount) of \(facts.count) elements. \(HiddenTestReport.useKindUI)"
    }
    return nil
}

// MARK: - queries

enum HiddenQueryStep {
    case descendants(XCUIElement.ElementType)
    case named(String)
    case type(XCUIElement.ElementType)
    case predicate(NSPredicate)
    case containing(XCUIElement.ElementType, String)
    case containingMatch(NSPredicate)
    case pick(Int)

    /// The element type the step asks for, if it asks for one.
    var elementType: XCUIElement.ElementType? {
        switch self {
        case .descendants(let type), .type(let type), .containing(let type, _): type
        default: nil
        }
    }

    var needsMenuBar: Bool {
        if case .descendants(let type) = self { return [.menu, .menuItem, .menuBar, .menuBarItem].contains(type) }
        return false
    }
}

/// What an NSPredicate reads from a node.
final class NodeProxy: NSObject {
    let node: HiddenElementNode
    init(_ node: HiddenElementNode) { self.node = node }
    @objc var identifier: String { node.identifier }
    @objc var label: String { node.label }
    @objc var title: String { node.title }
    @objc var value: Any? { exposedValue(node) }
    @objc var hasKeyboardFocus: Bool { node.focused }
    @objc var isEnabled: Bool { node.enabled }
    @objc var isSelected: Bool { node.selected }
}

func matches(_ node: HiddenElementNode, _ type: XCUIElement.ElementType) -> Bool { type == .any || node.type == type }

func isNamed(_ node: HiddenElementNode, _ name: String) -> Bool {
    [node.identifier, node.label, node.title, node.value, node.placeholder].contains(name)
}

func descendants(_ nodes: [HiddenElementNode], of index: Int) -> [Int] {
    nodes[index].children.flatMap { [$0] + descendants(nodes, of: $0) }
}

func evaluate(_ steps: [HiddenQueryStep], _ nodes: [HiddenElementNode]) -> [Int] {
    var found = nodes.isEmpty ? [] : [0]
    for step in steps {
        switch step {
        case .descendants(let type):
            var seen = Set<Int>()
            found = found.flatMap { descendants(nodes, of: $0) }.filter { matches(nodes[$0], type) && seen.insert($0).inserted }
        case .named(let name): found = found.filter { isNamed(nodes[$0], name) }
        case .type(let type): found = found.filter { matches(nodes[$0], type) }
        case .predicate(let predicate): found = found.filter { predicate.evaluate(with: NodeProxy(nodes[$0])) }
        case .containing(let type, let name):
            found = found.filter { index in
                descendants(nodes, of: index).contains { matches(nodes[$0], type) && isNamed(nodes[$0], name) }
            }
        case .containingMatch(let predicate):
            found = found.filter { index in
                descendants(nodes, of: index).contains { predicate.evaluate(with: NodeProxy(nodes[$0])) }
            }
        case .pick(let number): found = number < found.count ? [found[number]] : []
        }
    }
    return found
}
