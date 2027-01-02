import Testing
import UICore
import XCDriverCore

struct MarkFocusTests {
    private let roots = [
        AccessibilityNode(role: "AXWindow", children: [
            AccessibilityNode(role: "AXGroup", children: [AccessibilityNode(role: "AXButton")])
        ])
    ]

    private func mark(
        _ roots: [AccessibilityNode]? = nil, focused: [Bool], isInKeyWindow: [Bool]? = nil
    ) -> [Bool?] {
        let facts = focused.map { NodeFacts(selected: false, focused: $0, title: "", placeholder: "") }
        let marked = NodeFacts.markFocus(
            in: roots ?? self.roots, facts: facts, isInKeyWindow: isInKeyWindow ?? focused.map { _ in true })
        return marked.flatMap { $0.flattened() }.map(\.focused)
    }

    @Test func neverMarksASheet() {
        let sheet = [AccessibilityNode(role: "AXWindow", children: [AccessibilityNode(role: "AXSheet")])]

        #expect(mark(sheet, focused: [false, true]) == [nil, nil])
    }

    @Test func prefersTheElementOfTheKeyWindow() {
        let twoButtons = [AccessibilityNode(role: "AXButton"), AccessibilityNode(role: "AXButton")]

        #expect(mark(twoButtons, focused: [true, true], isInKeyWindow: [true, false]) == [true, nil])
    }

    @Test func marksTheFocusedElementRatherThanItsContainers() {
        #expect(mark(focused: [true, true, true]) == [nil, nil, true])
    }

    @Test func marksNothingWhenOnlyTheWindowHasTheFocus() {
        #expect(mark(focused: [true, false, false]) == [nil, nil, nil])
    }
}
