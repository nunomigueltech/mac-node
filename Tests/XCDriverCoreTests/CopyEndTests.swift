import Testing
import XCDriverCore

struct CopyEndTests {
    /// The harness turns a crash into exit 91; SIGSEGV is 11 and SIGABRT 6.
    @Test(arguments: ["exit 91", "signal 11", "signal 6"])
    func countsTheHarnesssExitAndACrashSignalAsACrash(_ exit: String) {
        #expect(CopyEnd.isCrash(exit))
    }

    /// Its own ends for memory, time and safety, a clean exit, and SIGKILL (9) and SIGTERM (15) from outside.
    @Test(arguments: ["exit 0", "exit 92", "exit 97", "exit 99", "signal 9", "signal 15", "signal 1"])
    func countsNoOtherEndAsACrash(_ exit: String) {
        #expect(!CopyEnd.isCrash(exit))
    }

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
