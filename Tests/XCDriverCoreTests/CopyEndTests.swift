import Testing
import XCDriverCore

struct CopyEndTests {
    @Test func aCopyOverItsMemoryLimitIsNamedAsSuch() {
        let log = "HARNESS loaded\nHARNESS END footprint 1044940528\n"
        #expect(
            CopyEnd.explanation(ofHarnessLog: log)
                == "The hidden copy of the app was ended for its memory: it held 1044 MB, over the limit of 1000 MB. "
                + "A smaller window, out of full screen, holds less")
    }

    @Test func aMemoryEndOfAnEarlierCopyDoesNotExplainALaterExit() {
        let earlier = "HARNESS copy start\nHARNESS END footprint 1044940528\n"
        #expect(CopyEnd.explanation(ofHarnessLog: earlier + "HARNESS copy start\nHARNESS END parent gone\n") == nil)
        #expect(CopyEnd.explanation(ofHarnessLog: earlier + "half a lineHARNESS copy start\n") == nil)
    }

    @Test func aMemoryEndSinceTheLastStartIsNamed() {
        let log = "HARNESS copy start\nHARNESS copy start\nHARNESS END footprint 1044940528\n"
        #expect(CopyEnd.explanation(ofHarnessLog: log)?.contains("held 1044 MB") == true)
    }

    @Test func aLogThatNamesNoReasonExplainsNothing() {
        #expect(CopyEnd.explanation(ofHarnessLog: "HARNESS END parent gone\n") == nil)
        #expect(CopyEnd.explanation(ofHarnessLog: "the app printed END footprint 5\n") == nil)
    }
}
