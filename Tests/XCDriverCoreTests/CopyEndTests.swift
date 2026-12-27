import Testing
import XCDriverCore

struct CopyEndTests {
    @Test func aCopyOverItsMemoryLimitIsNamedAsSuch() {
        let log = "HARNESS loaded\nHARNESS END footprint 1044940528\n"
        #expect(
            CopyEnd.explanation(ofHarnessLog: log)
                == "The hidden copy of the app was ended for its memory: it held 1044 MB, over the limit of 1000 MB. "
                + "End the session and start a new one; a smaller window, out of full screen, holds less")
    }

    @Test func aLogThatNamesNoReasonExplainsNothing() {
        #expect(CopyEnd.explanation(ofHarnessLog: "HARNESS END parent gone\n") == nil)
        #expect(CopyEnd.explanation(ofHarnessLog: "the app printed END footprint 5\n") == nil)
    }
}
