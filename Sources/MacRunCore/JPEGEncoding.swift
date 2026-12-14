import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct EncodedJPEG: Equatable, Sendable {
    public let data: Data
    public let pixelWidth: Int
    public let pixelHeight: Int
}

public enum JPEGSizing: Equatable, Sendable {
    /// Scales down so the long edge is at most this many pixels; smaller images keep their size.
    case fitLongEdge(maximumPixels: Int)
    /// Renders at exactly this pixel size, for one pixel per point screenshots.
    case exact(pixelWidth: Int, pixelHeight: Int)
}

public enum JPEGEncodingError: Error, CustomStringConvertible {
    case unreadableImage(URL)
    case invalidSize(width: Int, height: Int)
    case renderingFailed
    case encodingFailed

    public var description: String {
        switch self {
        case .unreadableImage(let url): "Cannot read an image from \(url.path)"
        case .invalidSize(let width, let height): "Cannot render an image of \(width)x\(height) pixels"
        case .renderingFailed: "Cannot render the image into a bitmap"
        case .encodingFailed: "Cannot encode the image as JPEG"
        }
    }
}

/// Headless (ImageIO and CoreGraphics only) JPEG encoding for screenshots and previews.
public enum JPEGEncoding {
    public static let quality = 0.7

    public static func encode(imageAt url: URL, sizing: JPEGSizing) throws -> EncodedJPEG {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            throw JPEGEncodingError.unreadableImage(url)
        }
        return try encode(image, sizing: sizing)
    }

    public static func encode(_ image: CGImage, sizing: JPEGSizing) throws -> EncodedJPEG {
        let (width, height) = targetSize(of: image, sizing: sizing)
        guard width > 0, height > 0 else { throw JPEGEncodingError.invalidSize(width: width, height: height) }

        let flattened = try renderOnWhite(image, width: width, height: height)
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw JPEGEncodingError.encodingFailed
        }
        CGImageDestinationAddImage(
            destination, flattened, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw JPEGEncodingError.encodingFailed }
        return EncodedJPEG(data: data as Data, pixelWidth: width, pixelHeight: height)
    }

    private static func targetSize(of image: CGImage, sizing: JPEGSizing) -> (width: Int, height: Int) {
        switch sizing {
        case .exact(let pixelWidth, let pixelHeight):
            return (pixelWidth, pixelHeight)
        case .fitLongEdge(let maximumPixels):
            let longEdge = max(image.width, image.height)
            guard longEdge > maximumPixels else { return (image.width, image.height) }
            let scale = Double(maximumPixels) / Double(longEdge)
            return (max(1, Int((Double(image.width) * scale).rounded())), max(1, Int((Double(image.height) * scale).rounded())))
        }
    }

    /// JPEG has no alpha channel, so transparent pixels are composited on white.
    private static func renderOnWhite(_ image: CGImage, width: Int, height: Int) throws -> CGImage {
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else {
            throw JPEGEncodingError.renderingFailed
        }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(bounds)
        context.interpolationQuality = .high
        context.draw(image, in: bounds)
        guard let rendered = context.makeImage() else { throw JPEGEncodingError.renderingFailed }
        return rendered
    }
}
