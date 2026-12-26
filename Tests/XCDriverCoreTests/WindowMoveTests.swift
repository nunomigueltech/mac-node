import Testing
import UICore
import XCDriverCore

struct WindowMoveTests {
    private func origin(afterPointerMovesTo pointer: Point) -> Point {
        WindowMove.origin(
            from: Point(x: 100, y: 200), pointerFrom: Point(x: 300, y: 700), to: pointer, windowHeight: 500,
            highestTop: 1050)
    }

    @Test func theWindowKeepsItsPlaceUnderThePointer() {
        #expect(origin(afterPointerMovesTo: Point(x: 340, y: 670)) == Point(x: 140, y: 170))
    }

    @Test func theTitleBarStopsBelowTheMenuBar() {
        #expect(origin(afterPointerMovesTo: Point(x: 300, y: 1100)) == Point(x: 100, y: 550))
    }
}
