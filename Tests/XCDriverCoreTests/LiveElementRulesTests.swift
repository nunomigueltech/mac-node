import Testing
import UICore
import XCDriverCore

struct LiveElementRulesTests {
    private func segmentedGroup(segmentXs: [Double], segmentWidth: Double) -> AccessibilityNode {
        AccessibilityNode(
            role: "AXTabGroup", frame: Frame(x: 0, y: 0, width: 420, height: 36),
            children: segmentXs.map {
                AccessibilityNode(role: "AXRadioButton", frame: Frame(x: $0, y: 0, width: segmentWidth, height: 36))
            })
    }

    @Test func segmentsBunchedInTheMiddleOfTheirGroupAreStandIns() {
        #expect(segmentedGroup(segmentXs: [169, 187, 205, 223, 241], segmentWidth: 10.25).hasStandInSegments)
    }

    @Test func segmentsThatFillTheirGroupAreReal() {
        #expect(!segmentedGroup(segmentXs: [2, 85, 169, 252, 336], segmentWidth: 82).hasStandInSegments)
    }

    @Test func aTabViewWithContentHasNoStandIns() {
        var tabView = segmentedGroup(segmentXs: [180, 210], segmentWidth: 30)
        tabView.children.append(AccessibilityNode(role: "AXGroup", frame: tabView.frame))
        #expect(!tabView.hasStandInSegments)
    }

    @Test func onlyADisabledControlIsRefused() {
        #expect(AccessibilityNode(role: "AXButton", enabled: false).isDisabledControl)
        #expect(!AccessibilityNode(role: "AXButton").isDisabledControl)
        #expect(!AccessibilityNode(role: "AXTextArea", enabled: false).isDisabledControl)
    }

    @Test(arguments: [
        Frame(x: .nan, y: 0, width: 1, height: 1), Frame(x: 0, y: 0, width: .infinity, height: 1),
        Frame(x: .infinity, y: .infinity, width: 0, height: 0),
    ])
    func aFrameWithNoFiniteValueReadsAsEmpty(_ frame: Frame) throws {
        let zeroed = frame.zeroedIfNotFinite

        #expect(zeroed == Frame(x: 0, y: 0, width: 0, height: 0))
        _ = try DriverJSON.encode(DriverResponse(id: "1", window: zeroed))
    }

    @Test func aFiniteFrameStaysAsItIs() {
        let frame = Frame(x: -10, y: 2, width: 3, height: 4)

        #expect(frame.zeroedIfNotFinite == frame)
    }

    @Test func aStandInSegmentIsClickedInItsEqualShareOfTheGroup() {
        let group = Frame(x: 10, y: 20, width: 300, height: 30)
        #expect(group.equalShare(at: 2, of: 3) == Frame(x: 210, y: 20, width: 100, height: 30))
    }

    @Test func aPointJustInsideAnEdgeIsPulledOntoIt() {
        let frame = Frame(x: 0, y: 0, width: 100, height: 50)
        #expect(frame.pullingToEdges(Point(x: 99, y: 25), within: 4) == Point(x: 100, y: 25))
        #expect(frame.pullingToEdges(Point(x: 2, y: 48), within: 4) == Point(x: 0, y: 50))
        #expect(frame.pullingToEdges(Point(x: 90, y: 25), within: 4) == Point(x: 90, y: 25))
    }
}
