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

@Test func convertsAFrameToPixelsRelativeToTheWindowOrigin() {
    let geometry = ScreenshotGeometry(pointSize: Size(width: 400, height: 300))
    let frame = Frame(x: 110, y: 70, width: 30, height: 20)
    #expect(geometry.pixelFrame(of: frame, origin: Point(x: 100, y: 50)) == Frame(x: 10, y: 20, width: 30, height: 20))
}

@Test func convertsAFrameToPixelsWithTheScaleOfACappedScreenshot() {
    let geometry = ScreenshotGeometry(pointSize: Size(width: 2560, height: 1440))
    #expect(
        geometry.pixelFrame(of: Frame(x: 1000, y: 600, width: 200, height: 100), origin: Point(x: 200, y: 100))
            == Frame(x: 400, y: 250, width: 100, height: 50))
}

@Test func keepsDevicePointFramesOnTheScreenWithoutAnOrigin() {
    let geometry = ScreenshotGeometry(pointSize: Size(width: 402, height: 874))
    let frame = Frame(x: 20, y: 30, width: 40, height: 50)
    #expect(geometry.pixelFrame(of: frame) == frame)
}

@Test func convertsPixelsBackToPoints() {
    let geometry = ScreenshotGeometry(pointSize: Size(width: 2560, height: 1440))
    #expect(geometry.point(forPixelX: 640, pixelY: 360) == Point(x: 1280, y: 720))
    let unscaled = ScreenshotGeometry(pointSize: Size(width: 400, height: 300))
    #expect(unscaled.point(forPixelX: 7, pixelY: 9) == Point(x: 7, y: 9))
}
