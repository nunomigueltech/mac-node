import Testing
import XCDriverCore

struct SavedFileNameTests {
    @Test func aPathIsCutToItsLastPartSoTheFileStaysInTheFolder() {
        #expect(SavedFileName.resolve("../../Desktop/words.txt", allowedExtensions: ["txt"]) == "words.txt")
    }

    @Test func theRequiredExtensionIsAddedUnlessAnAllowedOneIsTyped() {
        #expect(SavedFileName.resolve("words", allowedExtensions: ["txt"]) == "words.txt")
        #expect(SavedFileName.resolve("words.TXT", allowedExtensions: ["txt"]) == "words.TXT")
        #expect(SavedFileName.resolve("Book", allowedExtensions: []) == "Book")
    }

    @Test func whatNamesNoFileIsRefused() {
        for typed in ["", ".", "..", "/", "a/.."] {
            #expect(SavedFileName.resolve(typed, allowedExtensions: ["txt"]) == nil)
        }
    }
}
