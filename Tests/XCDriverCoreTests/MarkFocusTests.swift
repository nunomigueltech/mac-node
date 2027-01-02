import Testing
import UICore
import XCDriverCore

struct MarkFocusTests {
    private let roots = [
        AccessibilityNode(role: "AXWindow", children: [
            AccessibilityNode(role: "AXGroup", children: [AccessibilityNode(role: "AXButton")])
        ])
    ]

    private func mark(focused: [Bool]) -> [Bool?] {
        let facts = focused.map { NodeFacts(selected: false, focused: $0, title: "", placeholder: "") }
        return NodeFacts.markFocus(in: roots, facts: facts).flatMap { $0.flattened() }.map(\.focused)
    }

    @Test func marksTheFocusedElementRatherThanItsContainers() {
        #expect(mark(focused: [true, true, true]) == [nil, nil, true])
    }

    @Test func marksNothingWhenOnlyTheWindowHasTheFocus() {
        #expect(mark(focused: [true, false, false]) == [nil, nil, nil])
    }
}
