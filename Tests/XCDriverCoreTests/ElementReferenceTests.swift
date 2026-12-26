import Testing
import UICore
@testable import XCDriverCore

struct ElementReferenceTests {
    /// Menu items have no frame, so a stale index could else click the neighbour.
    @Test func tellsAMenuItemFromItsNeighbour() {
        let cut = AccessibilityNode(role: "AXMenuItem", identifier: "cut:", label: "Cut")
        let copy = AccessibilityNode(role: "AXMenuItem", identifier: "copy:", label: "Copy")

        #expect(ElementReference(index: 2, node: cut) != ElementReference(index: 2, node: copy))
    }
}
