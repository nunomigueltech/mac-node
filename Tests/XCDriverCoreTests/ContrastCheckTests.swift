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

    @Test func passesAnAuditThatGotAPicture() {
        #expect(ContrastCheck.findProblem(answeredPictures: 1, skippedPictures: 2, isTextShown: true) == nil)
    }
}
