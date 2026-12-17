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
