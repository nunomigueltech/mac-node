import Foundation

/// Whether an audit that was asked for the contrast checked it. The engine judges it on pictures that it asks for.
public enum ContrastCheck {
    /// The engine's name of the audit type.
    public static let auditType = "testTypeContrast"

    /// The engine's loop over a lower picture never ends, and takes memory until the copy is ended.
    public static let minimumPictureHeight = 5

    /// The rows of the window's picture that the engine gets for a place that shows in `rows`: a lower place gets
    /// rows next to it as well. Nil when the whole picture is too low.
    public static func chooseRows(shownIn rows: Range<Int>, pictureHeight: Int) -> Range<Int>? {
        guard pictureHeight >= minimumPictureHeight else { return nil }
        let height = max(rows.count, minimumPictureHeight)
        let top = min(rows.lowerBound, pictureHeight - height)
        return top..<top + height
    }

    /// `details` of a finding, with what to do when it is a contrast finding on an element that the window's picture
    /// holds only a part of: the engine judges that part alone, which may show none of its letters.
    public static func noteCutText(in details: String, type: String, elementFrame: CGRect, pictureFrame: CGRect) -> String {
        // A point of room, as a frame can be reported a fraction past an edge that it is flush with.
        let isCut = elementFrame.intersects(pictureFrame)
            && !pictureFrame.insetBy(dx: -1, dy: -1).contains(elementFrame)
        guard type == auditType, isCut else { return details }
        return "\(details) (this text is cut off at the window edge; scroll it into view and check again)"
    }

    /// Why it did not, or nil. An app that shows no text gives the engine nothing to ask for.
    public static func findProblem(answeredPictures: Int, skippedPictures: Int, isTextShown: Bool) -> String? {
        guard answeredPictures == 0 else { return nil }
        if skippedPictures > 0 {
            return "every picture it asked for lies outside the app's windows, so no contrast was checked"
        }
        return isTextShown ? "the engine asked for no picture although the app shows text, so no contrast was checked" : nil
    }
}
