import Foundation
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

/// What opens from a menu or lies in the menu bar.
let menuElementTypes: Set<XCUIElement.ElementType> = [.menu, .menuItem, .menuBar, .menuBarItem]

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
        if case .descendants(let type) = self { return menuElementTypes.contains(type) }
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
