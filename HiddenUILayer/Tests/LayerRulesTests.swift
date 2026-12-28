// Tests of the layer's own rules. A `hidden-ui` job does not compile this folder with a client's tests.
import AppKit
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

    @Test func showsOnlyWhatLiesInItsWindowSheetOrPopover() {
        let canvas = CGRect(x: 100, y: 100, width: 400, height: 300)
        func box(_ x: Double, _ y: Double) -> CGRect { CGRect(x: x, y: y, width: 50, height: 50) }
        let nodes = [
            HiddenElementNode(type: .application, children: [1, 6]),
            HiddenElementNode(type: .window, frame: CGRect(x: 100, y: 100, width: 200, height: 200), children: [2, 3, 4]),
            HiddenElementNode(type: .button, frame: box(110, 110)),
            // Scrolled partly out of the window: the picture shows the gap between the windows there.
            HiddenElementNode(type: .textView, frame: box(110, 280)),
            // A sheet reaches below its window, and what it holds is in the picture.
            HiddenElementNode(type: .sheet, frame: CGRect(x: 120, y: 250, width: 100, height: 120), children: [5]),
            HiddenElementNode(type: .button, frame: box(130, 310)),
            HiddenElementNode(type: .menuBar, frame: box(100, 100), children: [7]),
            HiddenElementNode(type: .menuBarItem, frame: box(100, 100)),
        ]
        func isShown(_ index: Int) -> Bool { isShownInPicture(index, of: nodes, showing: canvas) }

        #expect([1, 2, 4, 5].allSatisfy(isShown))
        #expect([3, 6, 7].allSatisfy { !isShown($0) })
    }

    @Test func showsNoElementThatAScrollViewClips() {
        let canvas = CGRect(x: 0, y: 0, width: 500, height: 500)
        let nodes = [
            HiddenElementNode(type: .application, children: [1]),
            HiddenElementNode(type: .window, frame: canvas, children: [2, 6]),
            HiddenElementNode(type: .scrollView, frame: CGRect(x: 0, y: 100, width: 500, height: 200), children: [3]),
            HiddenElementNode(type: .group, children: [4, 5]),
            HiddenElementNode(type: .textView, frame: CGRect(x: 10, y: 110, width: 100, height: 50)),
            // Inside the window, but what lies over the scroll view is drawn over its lower part.
            HiddenElementNode(type: .textView, frame: CGRect(x: 10, y: 280, width: 100, height: 50)),
            HiddenElementNode(type: .button, frame: CGRect(x: 10, y: 320, width: 50, height: 50)),
        ]
        func isShown(_ index: Int) -> Bool { isShownInPicture(index, of: nodes, showing: canvas) }

        #expect([2, 4, 6].allSatisfy(isShown))
        #expect(!isShown(5))
    }

    @Test func judgesAnElementOfAChildWindowByThatWindow() {
        let canvas = CGRect(x: 0, y: 0, width: 500, height: 500)
        let nodes = [
            HiddenElementNode(type: .application, children: [1]),
            HiddenElementNode(type: .window, frame: CGRect(x: 0, y: 0, width: 200, height: 200), children: [2]),
            // A panel, which the tree nests under its parent window, and which reaches outside it.
            HiddenElementNode(type: .window, frame: CGRect(x: 150, y: 150, width: 200, height: 200), children: [3, 4]),
            HiddenElementNode(type: .button, frame: CGRect(x: 250, y: 250, width: 50, height: 50)),
            // Inside the parent window, but cut by the panel.
            HiddenElementNode(type: .button, frame: CGRect(x: 130, y: 160, width: 50, height: 50)),
        ]

        #expect(isShownInPicture(3, of: nodes, showing: canvas))
        #expect(!isShownInPicture(4, of: nodes, showing: canvas))
    }

    @Test func showsNoElementWithoutASizeAndNoneOutsideThePicture() {
        let nodes = [
            HiddenElementNode(type: .application, children: [1]),
            HiddenElementNode(type: .window, frame: CGRect(x: 0, y: 0, width: 500, height: 500), children: [2, 3]),
            HiddenElementNode(type: .button),
            HiddenElementNode(type: .button, frame: CGRect(x: 450, y: 10, width: 20, height: 20)),
        ]
        let canvas = CGRect(x: 0, y: 0, width: 400, height: 500)

        #expect(!isShownInPicture(2, of: nodes, showing: canvas))
        #expect(!isShownInPicture(3, of: nodes, showing: canvas))
    }

    @Test func cutsTheFrameOutOfThePictureAtThePicturesScale() throws {
        // 8 by 4 pixels of a canvas of 4 by 2 points, so two pixels for each point.
        let picture = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        picture.setColor(NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1), atX: 4, y: 2)
        let png = try #require(picture.representation(using: .png, properties: [:]))

        let part = try #require(cropPicture(
            png, showing: CGRect(x: 10, y: 20, width: 4, height: 2), to: CGRect(x: 12, y: 21, width: 2, height: 1)))

        let cut = try #require(NSBitmapImageRep(data: part))
        #expect(cut.pixelsWide == 4 && cut.pixelsHigh == 2)
        #expect(cut.colorAt(x: 0, y: 0)?.alphaComponent == 1)
        #expect(cut.colorAt(x: 1, y: 0)?.alphaComponent == 0)
    }
}
