import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UICore
import UniformTypeIdentifiers

enum ScreenCapture {
    /// Writes a PNG of the capture area, one pixel per point: the windows of the area and nothing else on the screen.
    static func capture(_ area: CaptureArea, to outputPath: String) async throws {
        let windowIDs = Set(area.windows.map(\.windowID))
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let windows = content.windows.filter { windowIDs.contains($0.windowID) }
        guard windows.contains(where: { $0.windowID == area.mainWindow.windowID }) else {
            throw MacUIError.internalFailure("Window \(area.mainWindow.windowID) is not available for capture")
        }
        let areaRect = CGRect(x: area.bounds.x, y: area.bounds.y, width: area.bounds.width, height: area.bounds.height)
        guard let screen = area.screen,
            let display = content.displays.first(where: {
                $0.frame == CGRect(x: screen.x, y: screen.y, width: screen.width, height: screen.height)
            })
        else {
            throw MacUIError.internalFailure("No display holds the window of the app")
        }
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = areaRect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        configuration.width = Int(area.bounds.width)
        configuration.height = Int(area.bounds.height)
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(display: display, including: windows), configuration: configuration)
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
