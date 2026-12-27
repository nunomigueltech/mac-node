import UICore

extension Frame {
    /// An element without a place may have an infinite frame, which no answer can carry: it is the empty frame here.
    public static func ofFinite(x: Double, y: Double, width: Double, height: Double) -> Frame {
        guard [x, y, width, height].allSatisfy(\.isFinite) else { return Frame(x: 0, y: 0, width: 0, height: 0) }
        return Frame(x: x, y: y, width: width, height: height)
    }
}
