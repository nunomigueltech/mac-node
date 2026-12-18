import Foundation
import Testing

@testable import MacRunCore

private let lookupMessage = "Failed to look up screen 26: Failed to match screen with displayID 26."

private func failure(_ test: String, _ message: String, target: String? = "UITests") -> TestFailure {
    TestFailure(test: test, target: target, message: message)
}

private func counts(total: Int, passed: Int, failed: Int) -> TestCounts {
    TestCounts(total: total, passed: passed, failed: failed, skipped: 0, expectedFailures: 0)
}

@Suite struct ScreenLookupRetryTests {
    @Test func recognisesTheScreenLookupMessageWithAndWithoutTheFinalDot() {
        #expect(ScreenLookupRetry.screenID(inFailureMessage: lookupMessage) == 26)
        #expect(
            ScreenLookupRetry.screenID(
                inFailureMessage: "Failed to look up screen 2: Failed to match screen with displayID 2") == 2)
    }

    @Test func rejectsMessagesThatAreNotExactlyTheScreenLookupMessage() {
        let others = [
            "XCTAssertEqual failed",
            "Failed to look up screen : Failed to match screen with displayID 26.",
            "Failed to look up screen 26: Failed to match screen with displayID x.",
            "Failed to look up screen 26: Failed to match screen with displayID 26. Retrying",
            "Error: Failed to look up screen 26: Failed to match screen with displayID 26.",
            "Failed to look up screen 26: something else",
        ]
        for message in others {
            #expect(ScreenLookupRetry.screenID(inFailureMessage: message) == nil, "\(message)")
        }
    }

    @Test func selectsTestsWhoseEveryFailureIsAScreenLookupFailure() {
        let failures = [
            failure("UITests/A/testOne()", lookupMessage),
            failure("UITests/A/testTwo()", lookupMessage),
            failure("UITests/A/testTwo()", "XCTAssertTrue failed"),
            failure("UITests/A/testThree()", "XCTAssertEqual failed"),
            failure("UITests/A/testFour()", lookupMessage),
            failure("UITests/A/testOne()", lookupMessage),
        ]

        #expect(ScreenLookupRetry.testsToRetry(in: failures) == ["UITests/A/testOne()", "UITests/A/testFour()"])
    }

    @Test func doesNotSelectATestWithoutATarget() {
        #expect(ScreenLookupRetry.testsToRetry(in: [failure("A/testOne()", lookupMessage, target: nil)]).isEmpty)
    }

    @Test func collectsTheScreenIDsOfFailuresOnce() {
        let failures = [
            failure("A", lookupMessage),
            failure("B", "Failed to look up screen 24: Failed to match screen with displayID 24."),
            failure("C", lookupMessage),
            failure("D", "XCTAssertEqual failed"),
        ]

        #expect(ScreenLookupRetry.screenIDs(in: failures) == [24, 26])
    }

    @Test func collectsDistinctDisplayIDsFromXcodebuildOutput() {
        let log = """
            Test Case '-[UITests testOne]' started.
            2026-12-18 10:00:00.1 xcodebuild[1:2] [DisplayManager] Found 1 displays containing rect (0.0, 0.0, 10.0, 10.0): [2]
            [mac-run] some [bracketed] note
            2026-12-18 10:00:09.1 xcodebuild[1:2] [DisplayManager] Found 1 displays containing rect (0.0, 0.0, 10.0, 10.0): [26]  
            2026-12-18 10:00:10.1 xcodebuild[1:2] [DisplayManager] Found 1 displays containing rect (0.0, 0.0, 10.0, 10.0): [2]
            [DisplayManager] Found 2 displays containing rect (0, 0, 1, 1): [24, 2]
            """

        #expect(ScreenLookupRetry.displayIDs(inLog: log) == [2, 24, 26])
        #expect(ScreenLookupRetry.displayIDs(inLog: "nothing here").isEmpty)
    }

    @Test func formatsTheLogLinesAndTheWarning() {
        let retry = ScreenLookupRetryResult(
            run: TestRunResult(exitStatus: 0, counts: nil, failures: [], attachments: []),
            retriedTests: ["T/A/testOne()", "T/A/testTwo()", "T/A/testThree()"],
            failedAgainTests: ["T/A/testThree()"], wasRetryRead: true, screenIDs: [24, 26])

        #expect(
            ScreenLookupRetry.logLine(retriedCount: 3, screenIDs: [24, 26])
                == "Re-ran 3 tests that failed to look up screen 24, 26 (the display changed during the run)")
        #expect(
            ScreenLookupRetry.logLine(retriedCount: 1, screenIDs: [26])
                == "Re-ran 1 test that failed to look up screen 26 (the display changed during the run)")
        #expect(ScreenLookupRetry.displayIDsLine([2, 26]) == "Display IDs seen during the run: 2, 26")
        #expect(
            ScreenLookupRetry.warning(
                for: retry, firstBundleName: "test.xcresult", retryBundleName: "test-retry.xcresult", displayIDs: [2, 24, 26])
                == "Re-ran 3 tests that failed to look up screen 24, 26 (the display changed during the run): "
                + "T/A/testOne(), T/A/testTwo(), T/A/testThree(). "
                + "After the re-run, 2 passed and 1 failed again: T/A/testThree(). "
                + "Display IDs seen during the run: 2, 24, 26. "
                + "Counts, failures and failure screenshots combine both runs, the re-run replacing the first run for those tests. "
                + "Both result bundles are kept: test.xcresult (first run), test-retry.xcresult (re-run).")
    }

    @Test func leavesOutTheDisplayIDsFromTheWarningWhenThereIsOnlyOne() {
        let retry = ScreenLookupRetryResult(
            run: TestRunResult(exitStatus: 0, counts: nil, failures: [], attachments: []),
            retriedTests: ["T/A/testOne()"], failedAgainTests: [], wasRetryRead: true, screenIDs: [26])

        let warning = ScreenLookupRetry.warning(
            for: retry, firstBundleName: "a", retryBundleName: "b", displayIDs: [26])

        #expect(!warning.contains("Display IDs"))
    }

    // MARK: Combining

    private let first = TestRunResult(
        exitStatus: 65,
        counts: counts(total: 5, passed: 2, failed: 3),
        failures: [
            failure("T/A/testOne()", lookupMessage),
            failure("T/A/testTwo()", lookupMessage),
            failure("T/A/testReal()", "XCTAssertEqual failed"),
        ],
        attachments: [
            FailureAttachment(testIdentifier: "A/testOne()", path: "attachments/one.mp4"),
            FailureAttachment(testIdentifier: "T/A/testTwo()", path: "attachments/two.mp4"),
            FailureAttachment(testIdentifier: "A/testReal()", path: "attachments/real.mp4"),
            FailureAttachment(testIdentifier: nil, path: "attachments/unknown.mp4"),
        ])
    private let retried = ["T/A/testOne()", "T/A/testTwo()"]

    @Test func combinesAPassingRerunIntoAPassedRun() {
        let retry = TestRunResult(exitStatus: 0, counts: counts(total: 2, passed: 2, failed: 0), failures: [], attachments: [])

        let combined = ScreenLookupRetry.combine(first: first, retry: retry, retriedTests: retried)

        #expect(combined.run.counts == counts(total: 5, passed: 4, failed: 1))
        #expect(combined.run.failures.map(\.test) == ["T/A/testReal()"])
        #expect(combined.run.attachments.map(\.path) == ["attachments/real.mp4", "attachments/unknown.mp4"])
        #expect(combined.run.exitStatus == 65)
        #expect(combined.failedAgainTests.isEmpty)
        #expect(combined.wasRetryRead)
    }

    @Test func combinesARunWhoseOnlyFailuresWereRerunAndPassedIntoExitStatusZero() {
        let onlyLookupFailures = TestRunResult(
            exitStatus: 65, counts: counts(total: 3, passed: 1, failed: 2), failures: Array(first.failures.prefix(2)),
            attachments: [])
        let retry = TestRunResult(exitStatus: 0, counts: counts(total: 2, passed: 2, failed: 0), failures: [], attachments: [])

        let combined = ScreenLookupRetry.combine(first: onlyLookupFailures, retry: retry, retriedTests: retried)

        #expect(combined.run.counts == counts(total: 3, passed: 3, failed: 0))
        #expect(combined.run.exitStatus == 0)
    }

    @Test func keepsTheRerunsFailuresAndAttachmentsWhenTheRerunFails() {
        let rerunFailure = failure("T/A/testTwo()", "XCTAssertTrue failed")
        let retry = TestRunResult(
            exitStatus: 65, counts: counts(total: 2, passed: 1, failed: 1), failures: [rerunFailure],
            attachments: [FailureAttachment(testIdentifier: "A/testTwo()", path: "attachments-retry/two.mp4")])

        let combined = ScreenLookupRetry.combine(first: first, retry: retry, retriedTests: retried)

        #expect(combined.run.counts == counts(total: 5, passed: 3, failed: 2))
        #expect(combined.run.failures.map(\.message) == ["XCTAssertEqual failed", "XCTAssertTrue failed"])
        #expect(
            combined.run.attachments.map(\.path)
                == ["attachments/real.mp4", "attachments/unknown.mp4", "attachments-retry/two.mp4"])
        #expect(combined.failedAgainTests == ["T/A/testTwo()"])
        #expect(combined.run.exitStatus == 65)
    }

    @Test func keepsTheFirstRunWhenTheRerunHasNoCountsOrFewerTestsThanRetried() {
        let noCounts = TestRunResult(exitStatus: 65, counts: nil, failures: [], attachments: [])
        let tooFewTests = TestRunResult(exitStatus: 0, counts: counts(total: 1, passed: 1, failed: 0), failures: [], attachments: [])

        for retry in [noCounts, tooFewTests] {
            let combined = ScreenLookupRetry.combine(first: first, retry: retry, retriedTests: retried)

            #expect(combined.run == first)
            #expect(combined.failedAgainTests == retried)
            #expect(!combined.wasRetryRead)
        }
    }
}
