import Testing
import XCDriverCore

struct FullScreenRulesTests {
    @Test func aPrimaryWindowMayAlsoWhenItRefuses() {
        #expect(FullScreenRules.isAllowed(isPrimary: true, isRefused: true, isResizable: false))
    }

    @Test func anotherWindowMayOnlyWhenItIsResizableAndDoesNotRefuse() {
        #expect(FullScreenRules.isAllowed(isPrimary: false, isRefused: false, isResizable: true))
        #expect(!FullScreenRules.isAllowed(isPrimary: false, isRefused: true, isResizable: true))
        #expect(!FullScreenRules.isAllowed(isPrimary: false, isRefused: false, isResizable: false))
    }

    @Test func onlyAToolbarThatStaysKeepsTheTopOfTheContentCovered() {
        #expect(FullScreenRules.givesContentWholeWindow(hasVisibleToolbar: false, isToolbarHiddenByApp: false))
        #expect(FullScreenRules.givesContentWholeWindow(hasVisibleToolbar: true, isToolbarHiddenByApp: true))
        #expect(!FullScreenRules.givesContentWholeWindow(hasVisibleToolbar: true, isToolbarHiddenByApp: false))
    }
}
