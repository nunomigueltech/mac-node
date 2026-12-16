import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import MacRunCore

func makeSolidImage(width: Int, height: Int, red: CGFloat = 0.2, green: CGFloat = 0.4, blue: CGFloat = 0.8) -> CGImage {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

func writePNG(width: Int, height: Int, named name: String, in directory: URL) throws -> URL {
    let url = directory.appending(path: name)
    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, makeSolidImage(width: width, height: height), nil)
    try #require(CGImageDestinationFinalize(destination))
    return url
}

func readPixelSize(ofJPEG data: Data) throws -> (width: Int, height: Int) {
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    return (image.width, image.height)
}

@Test
func scalesWideImageToLongEdgeLimit() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let png = try writePNG(width: 3000, height: 1000, named: "wide.png", in: directory)

    let jpeg = try JPEGEncoding.encode(imageAt: png, sizing: .fitLongEdge(maximumPixels: 1024))

    #expect(jpeg.pixelWidth == 1024)
    #expect([341, 342].contains(jpeg.pixelHeight))
    let decoded = try readPixelSize(ofJPEG: jpeg.data)
    #expect(decoded.width == jpeg.pixelWidth && decoded.height == jpeg.pixelHeight)
}

@Test
func doesNotUpscaleSmallImage() throws {
    let jpeg = try JPEGEncoding.encode(makeSolidImage(width: 200, height: 100), sizing: .fitLongEdge(maximumPixels: 1024))

    #expect(jpeg.pixelWidth == 200)
    #expect(jpeg.pixelHeight == 100)
}

@Test
func encodesAtExactTargetSize() throws {
    let jpeg = try JPEGEncoding.encode(
        makeSolidImage(width: 1170, height: 2532), sizing: .exact(pixelWidth: 390, pixelHeight: 844))

    #expect(jpeg.pixelWidth == 390)
    #expect(jpeg.pixelHeight == 844)
    let decoded = try readPixelSize(ofJPEG: jpeg.data)
    #expect(decoded.width == 390 && decoded.height == 844)
}

@Test
func rejectsUnreadableImageFile() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let notAnImage = directory.appending(path: "broken.png")
    try Data("not an image".utf8).write(to: notAnImage)

    #expect(throws: JPEGEncodingError.self) {
        try JPEGEncoding.encode(imageAt: notAnImage, sizing: .fitLongEdge(maximumPixels: 1024))
    }
}
