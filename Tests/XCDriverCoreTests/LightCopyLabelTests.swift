import Testing
import UICore

@testable import XCDriverCore

struct LightCopyLabelTests {
    /// A picture rendered at any other size than its own is squeezed, and a click by coordinate then misses.
    @Test func thePictureIsTheCanvasWithTheLabelBelowOnePixelToAPoint() {
        let canvas = Frame(x: 20, y: 40, width: 303, height: 657)

        let picture = LightCopyLabel.pictureFrame(of: canvas)
        let geometry = ScreenshotGeometry(pointSize: Size(width: picture.width, height: picture.height))

        #expect((picture.x, picture.y) == (canvas.x, canvas.y))
        #expect(geometry.imageSize.height == 681)
        #expect(geometry.point(forPixelX: 100, pixelY: 650) == Point(x: 100, y: 650))
    }
}
