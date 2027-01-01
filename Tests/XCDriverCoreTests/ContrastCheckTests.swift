import Foundation
import Testing
@testable import XCDriverCore

struct ContrastCheckTests {
    @Test func failsAnAuditThatAskedForNoPictureOfShownText() {
        #expect(ContrastCheck.findProblem(answeredPictures: 0, skippedPictures: 0, isTextShown: true) != nil)
    }

    @Test func passesAnAppThatShowsNoText() {
        #expect(ContrastCheck.findProblem(answeredPictures: 0, skippedPictures: 0, isTextShown: false) == nil)
    }

    @Test func failsAnAuditWhosePicturesAllLayOutsideTheWindows() {
        #expect(ContrastCheck.findProblem(answeredPictures: 0, skippedPictures: 2, isTextShown: false) != nil)
    }

    @Test(arguments: [(0..<2, 0..<5), (98..<100, 95..<100), (40..<41, 40..<45)])
    func addsRowsOfThePictureToALowPlace(shownRows: Range<Int>, chosenRows: Range<Int>) {
        #expect(ContrastCheck.chooseRows(shownIn: shownRows, pictureHeight: 100) == chosenRows)
    }

    @Test(arguments: [0..<5, 20..<60, 95..<100])
    func keepsTheRowsOfAPlaceOfFivePixelsOrMore(shownRows: Range<Int>) {
        #expect(ContrastCheck.chooseRows(shownIn: shownRows, pictureHeight: 100) == shownRows)
    }

    @Test func choosesNoRowsOfAPictureLowerThanFivePixels() {
        #expect(ContrastCheck.chooseRows(shownIn: 0..<4, pictureHeight: 4) == nil)
    }

    private static let pictureFrame = CGRect(x: 100, y: 100, width: 400, height: 300)

    @Test(arguments: [
        CGRect(x: 200, y: 90, width: 50, height: 14), CGRect(x: 200, y: 390, width: 50, height: 14),
        CGRect(x: 90, y: 200, width: 50, height: 14), CGRect(x: 480, y: 200, width: 50, height: 14),
    ])
    func notesAContrastFindingOnTextCutAtAnEdgeOfThePicture(elementFrame: CGRect) {
        let details = ContrastCheck.noteCutText(
            in: "Low", type: ContrastCheck.auditType, elementFrame: elementFrame, pictureFrame: Self.pictureFrame)
        #expect(details == "Low (this text is cut off at the window edge; scroll it into view and check again)")
    }

    /// Whole at an edge, outside, and no element.
    @Test(arguments: [
        CGRect(x: 100, y: 386, width: 400, height: 14), CGRect(x: 200, y: 386.01, width: 50, height: 14),
        CGRect(x: 200, y: 500, width: 50, height: 14), CGRect.zero,
    ])
    func leavesAContrastFindingOnTextThatIsNotCut(elementFrame: CGRect) {
        let details = ContrastCheck.noteCutText(
            in: "Low", type: ContrastCheck.auditType, elementFrame: elementFrame, pictureFrame: Self.pictureFrame)
        #expect(details == "Low")
    }

    @Test func leavesAFindingOfAnotherTypeOnACutElement() {
        let details = ContrastCheck.noteCutText(
            in: "Small", type: "testTypeHitRegion", elementFrame: CGRect(x: 200, y: 390, width: 50, height: 14),
            pictureFrame: Self.pictureFrame)
        #expect(details == "Small")
    }

    @Test func passesAnAuditThatGotAPicture() {
        #expect(ContrastCheck.findProblem(answeredPictures: 1, skippedPictures: 2, isTextShown: true) == nil)
    }
}
