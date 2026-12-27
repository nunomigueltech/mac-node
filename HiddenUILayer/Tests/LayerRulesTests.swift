// Tests of the layer's own rules. A `hidden-ui` job does not compile this folder with a client's tests.
import Foundation
import Testing
import UICore
import XCDriverCore

struct LayerRulesTests {
    private func treeAnswer(nodes: Int, facts: Int) -> DriverResponse {
        var response = DriverResponse(
            id: "1", tree: [AccessibilityNode](repeating: AccessibilityNode(role: "AXGroup"), count: nodes))
        response.facts = [NodeFacts](
            repeating: NodeFacts(selected: false, focused: false, title: "", placeholder: ""), count: facts)
        return response
    }

    @Test func trustsATreeWithOneFactForEachNode() {
        #expect(findTreeProblem(treeAnswer(nodes: 2, facts: 2)) == nil)
    }

    @Test func refusesACutTree() {
        #expect(findTreeProblem(treeAnswer(nodes: 2, facts: 3)) != nil)
    }

    @Test func refusesATreeRequestAnsweredWithAnError() {
        let answer = DriverResponse(id: "1", exitCode: 65, message: "a dialog")

        #expect(findTreeProblem(answer) == "a dialog")
    }

    @Test func tellsDialogsAndSearchFieldsApart() {
        #expect(HiddenElementTypes.type(role: "AXWindow", subrole: "AXDialog") == .dialog)
        #expect(HiddenElementTypes.type(role: "AXTextField", subrole: "AXSearchField") == .searchField)
    }

    @Test func doesNotAnswerForTypesItNeverProduces() {
        #expect(!HiddenElementTypes.supported.contains(.toggle))
        #expect(HiddenElementTypes.supported.contains(.alert))
    }

    @Test func namesNoFileOfTheLayerAsTheTestsOwn() {
        #expect(HiddenTestRun.isTestSource(URL(filePath: "/src/AlphaUITests.swift")))
        #expect(!HiddenTestRun.isTestSource(URL(filePath: "/package/HiddenUILayer-XCUIElements.swift")))
    }

    @Test func takesOnlyCommandQAndTheAppMenusQuitItemForAQuit() {
        #expect(HiddenCopy.isQuitShortcut("q", .command))
        #expect(!HiddenCopy.isQuitShortcut("q", [.command, .shift]))
        #expect(HiddenCopy.isQuitItem(["Carrel Writer", "Quit Carrel Writer"]))
        #expect(!HiddenCopy.isQuitItem(["File", "Close", "Quit Reading"]))
    }

    @Test func letsOnlyCommandShortcutsPastAnOpenMenuBarMenu() {
        #expect(HiddenCopy.reachesAppPastOpenBarMenu([.command, .shift]))
        #expect(!HiddenCopy.reachesAppPastOpenBarMenu([]))
    }

    @Test func asksTheEngineForTheAuditTypesTheTestNames() {
        #expect(XCUIAccessibilityAuditType([.contrast, .hitRegion]).engineNames == ["testTypeContrast", "testTypeHitRegion"])
        #expect(XCUIAccessibilityAuditType.all.engineNames.count == 6)
        #expect(XCUIAccessibilityAuditType.all.subtracting(.contrast).engineNames.count == 5)
        // macOS has no audit of it, so the copy refuses it instead of auditing the rest alone.
        #expect(XCUIAccessibilityAuditType([.contrast, .dynamicType]).engineNames == ["testTypeContrast", "testTypeDynamicType"])
        #expect(XCUIAccessibilityAuditType(engineName: "testTypeAction") == .action)
        #expect(XCUIAccessibilityAuditType(engineName: "testTypeFuture") == [])
    }

    @Test func clicksAMovedElementOnlyWhereNoOtherIsLikeIt() {
        let row = HiddenElementNode(type: .button, identifier: "tick", label: "Tick")
        let other = HiddenElementNode(type: .button, identifier: "add", label: "Add")

        #expect(findRetryProblem(of: row, among: [row, other], again: row, among: [other, row]) == nil)
        // Another row is like it, or was before this one left.
        #expect(findRetryProblem(of: row, among: [row, row], again: row, among: [row, row]) != nil)
        #expect(findRetryProblem(of: row, among: [row, row], again: row, among: [row]) != nil)
        #expect(findRetryProblem(of: row, among: [row], again: other, among: [other]) != nil)
    }

    @Test func matchesAnAuditFindingToAFrameThatRoundsDifferently() {
        let tree = CGRect(x: 10, y: 20.5, width: 30, height: 40)
        #expect(isSameFrame(tree, Frame(x: 10, y: 21, width: 30, height: 40)))
        #expect(!isSameFrame(tree, Frame(x: 10, y: 23, width: 30, height: 40)))
    }
}
