import Testing
import UICore

@testable import XCDriverCore

@Test func scrollsDownAndRightWithNegativeDeltas() {
    let down = ScrollDelta.delta(for: .down, amount: 2)
    let right = ScrollDelta.delta(for: .right, amount: 2)
    #expect(down.deltaX == 0 && down.deltaY == -2 * ScrollDelta.deltaPerAmount)
    #expect(right.deltaY == 0 && right.deltaX == -2 * ScrollDelta.deltaPerAmount)
}

@Test func scrollsUpAndLeftWithPositiveDeltas() {
    let up = ScrollDelta.delta(for: .up, amount: 1)
    let left = ScrollDelta.delta(for: .left, amount: 1)
    #expect(up.deltaY == ScrollDelta.deltaPerAmount && up.deltaX == 0)
    #expect(left.deltaX == ScrollDelta.deltaPerAmount && left.deltaY == 0)
}

@Test func turnsXCUITestDeltasIntoScrollsOfBothAxes() {
    let moves = ScrollDelta.moves(deltaX: -120, deltaY: 50)
    #expect(moves.map(\.direction) == [.right, .up])
    #expect(moves.map(\.amount) == [3, 1])
    #expect(ScrollDelta.moves(deltaX: 1, deltaY: 0).map(\.direction) == [.left])
    #expect(ScrollDelta.moves(deltaX: 0, deltaY: 0).isEmpty)
}
