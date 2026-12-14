import Testing

@testable import UICore

@Test func keepsOnePixelPerPointBelowTheCap() {
    let geometry = ScreenshotGeometry(pointSize: Size(width: 402, height: 874))
    #expect(geometry.scale == 1)
    #expect(geometry.imageSize == PixelSize(width: 402, height: 874))
}

@Test func capsTheLongEdgeAt1280() {
    let geometry = ScreenshotGeometry(pointSize: Size(width: 2560, height: 1440))
    #expect(geometry.scale == 0.5)
    #expect(geometry.imageSize == PixelSize(width: 1280, height: 720))
}

@Test func capsATallImageOnItsHeight() {
    #expect(ScreenshotGeometry(pointSize: Size(width: 800, height: 1600)).imageSize == PixelSize(width: 640, height: 1280))
}

@Test func convertsPixelsBackToPoints() {
    let geometry = ScreenshotGeometry(pointSize: Size(width: 2560, height: 1440))
    #expect(geometry.point(forPixelX: 640, pixelY: 360) == Point(x: 1280, y: 720))
    let unscaled = ScreenshotGeometry(pointSize: Size(width: 400, height: 300))
    #expect(unscaled.point(forPixelX: 7, pixelY: 9) == Point(x: 7, y: 9))
}
