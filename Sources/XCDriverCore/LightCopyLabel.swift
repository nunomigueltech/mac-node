import UICore

/// A light iPhone copy's picture gets a strip below it, so that nobody takes it for an iPhone's. Below, so that the
/// points of clicks and of the tree stay the same: both are measured from the top left of the canvas.
public enum LightCopyLabel {
    public static let text = "Light copy, not an iPhone"
    public static let height = 24.0

    /// The frame, with the origin at the top left, of the picture of a canvas with this frame.
    public static func pictureFrame(of canvas: Frame) -> Frame {
        Frame(x: canvas.x, y: canvas.y, width: canvas.width, height: canvas.height + height)
    }
}
