import UICore

/// How far `XCUICoordinate.scroll(byDeltaX:deltaY:)` moves for a `scroll` command's `amount`.
public enum ScrollDelta {
    /// Measured on the Mac with a SwiftUI `ScrollView`: one `amount` of macui (5 lines) moved the content by 50
    /// points, and a delta of N moved it by N points.
    public static let deltaPerAmount = 50.0

    /// The scrolls that together move by the deltas of XCUITest's `scroll(byDeltaX:deltaY:)`, whose positive
    /// deltas scroll left and up. An amount covers its axis's distance, rounded up.
    public static func moves(deltaX: Double, deltaY: Double) -> [(direction: ScrollDirection, amount: Int)] {
        [(deltaX, ScrollDirection.left, .right), (deltaY, .up, .down)].compactMap { delta, positive, negative in
            let amount = Int((abs(delta) / deltaPerAmount).rounded(.up))
            return amount > 0 ? (delta > 0 ? positive : negative, amount) : nil
        }
    }

    public static func delta(for direction: ScrollDirection, amount: Int) -> (deltaX: Double, deltaY: Double) {
        let distance = Double(amount) * deltaPerAmount
        switch direction {
        case .up: return (0, distance)
        case .down: return (0, -distance)
        case .left: return (distance, 0)
        case .right: return (-distance, 0)
        }
    }
}
