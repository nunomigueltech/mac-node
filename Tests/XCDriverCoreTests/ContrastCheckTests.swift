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

    @Test func passesAnAuditThatGotAPicture() {
        #expect(ContrastCheck.findProblem(answeredPictures: 1, skippedPictures: 2, isTextShown: true) == nil)
    }
}
