import AppKit
import XCTest

/// How long an element that moves while its picture is taken is looked at again.
private let pictureLimitSeconds: TimeInterval = 3

extension XCUIElement {
    /// The element's part of the copy's picture, and for the app the whole picture. An element that the picture does
    /// not show fails the test: any other picture would pass for the element's own.
    func screenshot() -> XCUIScreenshot {
        if self === app {
            return XCUIScreenshot(pngRepresentation: takePicture()?.png ?? Data())
        }
        let none = XCUIScreenshot(pngRepresentation: Data())
        let deadline = Date().addingTimeInterval(pictureLimitSeconds)
        repeat {
            guard let before = settledLook(file: origin.file, line: origin.line), let picture = takePicture(),
                let after = settledLook(file: origin.file, line: origin.line)
            else { return none }
            // The frame and the picture are of two moments: they belong together only when the element stayed.
            let frame = after.nodes[after.index].frame
            guard frame == before.nodes[before.index].frame else { continue }
            guard isShownInPicture(after.index, of: after.nodes, showing: picture.canvas),
                let part = cropPicture(picture.png, showing: picture.canvas, to: frame)
            else {
                HiddenTestRun.failUnsupported(
                    "a picture of \(path), which the copy's picture does not show", file: origin.file, line: origin.line)
                return none
            }
            return XCUIScreenshot(pngRepresentation: part)
        } while Date() < deadline
        XCTFail("\(path) kept moving while its picture was taken", file: origin.file, line: origin.line)
        return none
    }

    /// The copy's picture, or nil after failing the test where there is none.
    private func takePicture() -> (png: Data, canvas: CGRect)? {
        guard let copy = app.copy else {
            XCTFail("A picture is taken before a hidden copy was launched", file: origin.file, line: origin.line)
            return nil
        }
        guard let picture = copy.picture() else {
            HiddenTestRun.failUnsupported("a picture of an app without a window", file: origin.file, line: origin.line)
            return nil
        }
        return picture
    }
}

/// Whether the copy's picture, which shows `canvas` of the screen, shows the element at `index` where the tree has
/// it. It does for an element that lies wholly inside the nearest window, sheet or popover that holds it, and inside
/// every scroll view within that: beyond those the picture holds something else. Menus and the menu bar are not drawn at their places in
/// the tree.
func isShownInPicture(_ index: Int, of nodes: [HiddenElementNode], showing canvas: CGRect) -> Bool {
    func findPath(from position: Int) -> [HiddenElementNode]? {
        if position == index { return [nodes[position]] }
        for child in nodes[position].children {
            if let rest = findPath(from: child) { return [nodes[position]] + rest }
        }
        return nil
    }
    // Without the application, which is the first node.
    guard let path = findPath(from: 0)?.dropFirst(), let element = path.last,
        !path.contains(where: { menuElementTypes.contains($0.type) })
    else { return false }
    let windowPosition = path.lastIndex { [.window, .sheet, .dialog, .popover].contains($0.type) } ?? path.startIndex
    // A scroll view outside a window, sheet or popover does not clip what that shows.
    let scrollViews = path[windowPosition...].dropLast().filter { $0.type == .scrollView }
    let visible = scrollViews.reduce(path[windowPosition].frame.intersection(canvas)) { $0.intersection($1.frame) }
    // Half a point, for frames that are not whole points.
    return !element.frame.isEmpty && visible.insetBy(dx: -0.5, dy: -0.5).contains(element.frame)
}

/// The part of the picture at `frame`, a frame on the screen, at the picture's own scale.
func cropPicture(_ png: Data, showing canvas: CGRect, to frame: CGRect) -> Data? {
    guard canvas.width > 0, let picture = NSBitmapImageRep(data: png)?.cgImage else { return nil }
    let scale = CGFloat(picture.width) / canvas.width
    let pixels = CGRect(
        x: ((frame.minX - canvas.minX) * scale).rounded(), y: ((frame.minY - canvas.minY) * scale).rounded(),
        width: (frame.width * scale).rounded(), height: (frame.height * scale).rounded())
    return picture.cropping(to: pixels).flatMap {
        NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:])
    }
}
