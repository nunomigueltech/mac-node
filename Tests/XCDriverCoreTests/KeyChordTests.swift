import Testing
import UICore
@testable import XCDriverCore

struct KeyChordTests {
    @Test(arguments: [(">", [Modifier.cmd]), (".", [.cmd, .shift]), (">", [.cmd, .shift])])
    func theWaysToWriteShiftedPunctuationAreOneChord(key: String, modifiers: [Modifier]) {
        #expect(KeyChord(key: key, modifiers: Set(modifiers)) == KeyChord(key: ">", modifiers: [.cmd, .shift]))
    }

    @Test func anUpperCaseLetterMeansShift() {
        #expect(KeyChord(key: "F", modifiers: [.cmd]) == KeyChord(key: "f", modifiers: [.cmd, .shift]))
    }

    @Test func shiftMakesAnotherChord() {
        #expect(KeyChord(key: ".", modifiers: [.cmd]) != KeyChord(key: ">", modifiers: [.cmd]))
    }

    @Test func knowsTheShortcutsThatLeaveTheApp() {
        #expect(KeyChord(key: " ", modifiers: [.cmd, .control]).opensSystemWindow)
        #expect(KeyChord(key: "D", modifiers: [.cmd, .control]).opensSystemWindow)
        #expect(KeyChord(key: "?", modifiers: [.cmd]).opensHelpSearch)
        #expect(!KeyChord(key: "/", modifiers: [.cmd]).opensHelpSearch)
    }
}
