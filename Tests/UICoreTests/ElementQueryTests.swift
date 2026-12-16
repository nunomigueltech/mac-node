import Testing

@testable import UICore

private let tree = AccessibilityNode(
    role: "AXApplication",
    children: [
        AccessibilityNode(role: "AXButton", identifier: "save", label: "Save"),
        AccessibilityNode(role: "AXButton", identifier: "cancel", label: "Dup"),
        AccessibilityNode(role: "AXStaticText", label: "Dup"),
    ])

@Test func findsTheElementWithAnIdentifier() throws {
    #expect(try ElementQuery.identifier("save").findSingleMatch(in: [tree]).label == "Save")
}

@Test func findsTheElementWithALabel() throws {
    #expect(try ElementQuery.label("Save").findSingleMatch(in: [tree]).identifier == "save")
}

@Test func reportsAnElementThatIsNotFound() {
    #expect(throws: MacUIError.invalidInput("No element with identifier \"nope\" found")) {
        try ElementQuery.identifier("nope").findSingleMatch(in: [tree])
    }
}

@Test func reportsAmbiguousLabelsWithTheirCount() {
    #expect(throws: MacUIError.self) { try ElementQuery.label("Dup").findSingleMatch(in: [tree]) }
    do {
        _ = try ElementQuery.label("Dup").findSingleMatch(in: [tree])
    } catch {
        #expect("\(error)".hasPrefix("2 elements have"))
    }
}

@Test func matchesExactlyNotBySubstring() {
    #expect(throws: MacUIError.self) { try ElementQuery.label("Sav").findSingleMatch(in: [tree]) }
}

@Test func indexFollowsDocumentOrder() throws {
    let nodes = tree.flattened()
    #expect(try ElementQuery.identifier("cancel").indexOfSingleMatch(in: nodes) == 2)
}

@Test func truncatesATreeToADepth() {
    #expect(tree.truncated(toDepth: 1).children.isEmpty)
    #expect(tree.truncated(toDepth: 2).children.count == 3)
}
