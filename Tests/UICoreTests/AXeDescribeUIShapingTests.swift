import Foundation
import Testing

@testable import UICore

private let sample = """
    [{"type": "Application", "role": "AXApplication", "AXLabel": "Demo", "AXUniqueId": "",
      "frame": {"x": 0, "y": 0, "width": 402, "height": 874}, "enabled": true,
      "children": [
        {"type": "Button", "role": "AXButton", "AXLabel": "Save", "AXUniqueId": "save-button",
         "AXIdentifier": "ignored", "frame": {"x": 10.5, "y": 20, "width": 80, "height": 44}, "enabled": false, "children": []},
        {"type": "TextField", "AXIdentifier": "name-field", "title": "Name", "AXValue": 42,
         "frame": {"x": 1, "y": 2, "width": 3, "height": 4}}
      ]}]
    """

@Test func shapesRootsAndChildren() throws {
    let roots = try AXeDescribeUIShaping.shape(json: Data(sample.utf8))
    #expect(roots.count == 1)
    #expect(roots[0].role == "AXApplication")
    #expect(roots[0].label == "Demo")
    #expect(roots[0].frame == Frame(x: 0, y: 0, width: 402, height: 874))
    #expect(roots[0].children.count == 2)
}

@Test func prefersUniqueIDOverIdentifierAndIgnoresEmptyOnes() throws {
    let roots = try AXeDescribeUIShaping.shape(json: Data(sample.utf8))
    #expect(roots[0].identifier == nil)
    #expect(roots[0].children[0].identifier == "save-button")
    #expect(roots[0].children[1].identifier == "name-field")
}

@Test func fallsBackToTypeForRoleAndTitleForLabel() throws {
    let field = try AXeDescribeUIShaping.shape(json: Data(sample.utf8))[0].children[1]
    #expect(field.role == "TextField")
    #expect(field.label == "Name")
    #expect(field.value == "42")
    #expect(field.enabled)
}

@Test func keepsDisabledStateAndFractionalFrames() throws {
    let button = try AXeDescribeUIShaping.shape(json: Data(sample.utf8))[0].children[0]
    #expect(!button.enabled)
    #expect(button.frame.x == 10.5)
}

@Test func acceptsASingleRootObject() throws {
    let roots = try AXeDescribeUIShaping.shape(json: Data(#"{"role": "AXWindow"}"#.utf8))
    #expect(roots.map(\.role) == ["AXWindow"])
}

@Test func rejectsOutputThatIsNotJSON() {
    #expect(throws: AXeDescribeUIShaping.Failure.self) { try AXeDescribeUIShaping.shape(json: Data("oops".utf8)) }
}

@Test func encodesNodesWithSortedKeysAndWithoutAbsentFields() throws {
    let node = AccessibilityNode(role: "AXButton", label: "Go", frame: Frame(x: 1, y: 2, width: 3, height: 4))
    let json = String(decoding: try UICoreJSON.encode(node), as: UTF8.self)
    #expect(json == #"{"children":[],"enabled":true,"frame":{"height":4,"width":3,"x":1,"y":2},"label":"Go","role":"AXButton"}"#)
}
