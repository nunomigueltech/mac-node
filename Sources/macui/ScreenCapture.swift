import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UICore
import UniformTypeIdentifiers

enum ScreenCapture {
    /// Writes a PNG of the window, one pixel per point.
    static func capture(windowID: UInt32, size: Size, to outputPath: String) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
            throw MacUIError.internalFailure("Window \(windowID) is not available for capture")
        }
        let configuration = SCStreamConfiguration()
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration)
        try writePNG(image, to: outputPath)
    }

    private static func writePNG(_ image: CGImage, to path: String) throws {
        guard
            let destination = CGImageDestinationCreateWithURL(
                URL(filePath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw MacUIError.internalFailure("Cannot create \(path)") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw MacUIError.internalFailure("Cannot write the PNG to \(path)")
        }
    }
}
