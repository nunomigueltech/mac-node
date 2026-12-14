import Foundation

public struct PixelSize: Equatable, Sendable {
    public let width: Int
    public let height: Int
}

/// Relates screenshot pixels to points. One pixel per point, unless the long edge would pass
/// `maxLongEdgePixels`, in which case the image is scaled down to fit.
public struct ScreenshotGeometry: Equatable, Sendable {
    public static let maxLongEdgePixels = 1280.0

    public let pointSize: Size

    public init(pointSize: Size) {
        self.pointSize = pointSize
    }

    /// Image pixels per point.
    public var scale: Double {
        let longEdge = max(pointSize.width, pointSize.height)
        return longEdge > Self.maxLongEdgePixels ? Self.maxLongEdgePixels / longEdge : 1
    }

    public var imageSize: PixelSize {
        PixelSize(
            width: max(1, Int((pointSize.width * scale).rounded())),
            height: max(1, Int((pointSize.height * scale).rounded())))
    }

    public func point(forPixelX pixelX: Double, pixelY: Double) -> Point {
        Point(x: pixelX / scale, y: pixelY / scale)
    }
}
