import Testing
import XCDriverCore

struct MenuSeparatorsTests {
    @Test func dropsLeadingTrailingAndRepeatedSeparators() {
        let tidied = MenuSeparators.tidy(["-", "a", "-", "-", "b", "-", "-"], isSeparator: { $0 == "-" })

        #expect(tidied == ["a", "-", "b"])
    }

    @Test func leavesNothingOfAMenuThatHoldsOnlySeparators() {
        #expect(MenuSeparators.tidy(["-", "-"], isSeparator: { $0 == "-" }).isEmpty)
    }
}
