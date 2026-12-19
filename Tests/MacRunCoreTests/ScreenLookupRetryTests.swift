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

    @Test func collectsDisplayIDsOnlyFromLinesThatListOneDisplay() {
        let log = """
            Test Case '-[UITests testOne]' started.
            2026-12-18 10:00:00.1 xcodebuild[1:2] [DisplayManager] Found 1 displays containing rect (0.0, 0.0, 10.0, 10.0): [2]
            [mac-run] some [bracketed] note
            2026-12-18 10:00:09.1 xcodebuild[1:2] [DisplayManager] Found 1 displays containing rect (0.0, 0.0, 10.0, 10.0): [26]  
            2026-12-18 10:00:10.1 xcodebuild[1:2] [DisplayManager] Found 1 displays containing rect (0.0, 0.0, 10.0, 10.0): [2]
            [DisplayManager] Found 2 displays containing rect (0, 0, 1, 1): [24, 7]
            [DisplayManager] Found 0 displays containing rect (0, 0, 1, 1): []
            """

        #expect(ScreenLookupRetry.displayIDs(inLog: log) == [2, 26])
        #expect(ScreenLookupRetry.displayIDs(inLog: "nothing here").isEmpty)
    }

    @Test func formatsTheLogLinesAndTheWarnings() {
        let bundles = ScreenLookupRetry.BundleNames(firstRun: "test.xcresult", retry: "test-retry.xcresult")
        let retried = ["T/A/testOne()", "T/A/testTwo()", "T/A/testThree()", "T/A/testFour()"]
        let results: [String: TestCaseResult] = [
            "T/A/testOne()": .passed, "T/A/testTwo()": .skipped, "T/A/testThree()": .failed, "T/A/testFour()": .other,
        ]

        #expect(
            ScreenLookupRetry.logLine(retriedCount: 3, screenIDs: [24, 26])
                == "Re-ran 3 tests that failed to look up screen 24, 26 (the display changed during the run)")
        #expect(
            ScreenLookupRetry.logLine(retriedCount: 1, screenIDs: [26])
                == "Re-ran 1 test that failed to look up screen 26 (the display changed during the run)")
        #expect(
            ScreenLookupRetry.unreadLogLine(retriedCount: 2)
                == "The re-run of 2 tests could not be read; the first run stands")
        #expect(ScreenLookupRetry.displayIDsLine([2, 26]) == "Display IDs seen during the run: 2, 26")
        #expect(
            ScreenLookupRetry.warning(retriedTests: retried, retryResults: results, screenIDs: [26], bundles: bundles)
                == "Re-ran 4 tests that failed to look up screen 26 (the display changed during the run): "
                + "T/A/testOne(), T/A/testTwo(), T/A/testThree(), T/A/testFour(). "
                + "After the re-run: 1 passed, 2 failed again, 1 skipped. "
                + "Failed again: T/A/testThree(), T/A/testFour(). "
                + "Result bundles: test.xcresult (first run), test-retry.xcresult (re-run); see docs/mac-run.md#screen-lookup-re-run.")
        #expect(
            ScreenLookupRetry.unreadWarning(retriedTests: ["T/A/testOne()"], bundles: bundles)
                == "The re-run of 1 test could not be read; the first run stands: T/A/testOne(). "
                + "Result bundles: test.xcresult (first run), test-retry.xcresult (re-run); see docs/mac-run.md#screen-lookup-re-run.")
    }

    // MARK: Combining

    private let retried = ["T/A/testOne()", "T/A/testTwo()"]

    private func makeFirstRun(
        counts firstCounts: TestCounts = counts(total: 5, passed: 2, failed: 3),
        failures: [TestFailure]? = nil
    ) -> TestRunResult {
        TestRunResult(
            exitStatus: 65, counts: firstCounts,
            failures: failures ?? [
                failure("T/A/testOne()", lookupMessage),
                failure("T/A/testTwo()", lookupMessage),
                failure("T/A/testReal()", "XCTAssertEqual failed"),
            ],
            caseResults: nil,
            attachments: [
                FailureAttachment(testIdentifier: "A/testOne()", path: "attachments/one.mp4"),
                FailureAttachment(testIdentifier: "T/A/testTwo()", path: "attachments/two.mp4"),
                FailureAttachment(testIdentifier: "A/testReal()", path: "attachments/real.mp4"),
                FailureAttachment(testIdentifier: nil, path: "attachments/unknown.mp4"),
            ])
    }

    private func makeRetry(
        exitStatus: Int32 = 0, counts retryCounts: TestCounts? = counts(total: 2, passed: 2, failed: 0),
        failures: [TestFailure]? = [], results: [String: TestCaseResult]? = nil,
        attachments: [FailureAttachment] = []
    ) -> TestRunResult {
        TestRunResult(
            exitStatus: exitStatus, counts: retryCounts, failures: failures,
            caseResults: results ?? ["T/A/testOne()": .passed, "T/A/testTwo()": .passed], attachments: attachments)
    }

    /// Combines as if the first run executed every test it was expected to.
    private func combineExpectingEveryTest(first: TestRunResult, retry: TestRunResult) -> TestRunResult? {
        ScreenLookupRetry.combine(
            first: first, retry: retry, retriedTests: retried, expectedTestCount: first.counts?.total)
    }

    @Test func combinesAPassingRerunAndKeepsTheOtherFailureAndExitStatus() throws {
        let combined = try #require(combineExpectingEveryTest(first: makeFirstRun(), retry: makeRetry()))

        #expect(combined.counts == counts(total: 5, passed: 4, failed: 1))
        #expect(combined.failures?.map(\.test) == ["T/A/testReal()"])
        #expect(combined.attachments.map(\.path) == ["attachments/real.mp4", "attachments/unknown.mp4"])
        #expect(combined.exitStatus == 65)
    }

    @Test func takesTheRerunsExitStatusWhenTheRetriedTestsExplainEveryFirstRunFailure() throws {
        let first = makeFirstRun(counts: counts(total: 3, passed: 1, failed: 2), failures: Array(makeFirstRun().failures!.prefix(2)))

        let combined = try #require(combineExpectingEveryTest(first: first, retry: makeRetry()))

        #expect(combined.counts == counts(total: 3, passed: 3, failed: 0))
        #expect(combined.exitStatus == 0)
    }

    @Test func keepsTheFirstRunsExitStatusForAFailureTheRetriedTestsDoNotExplain() throws {
        let failuresOfRetriedTestsOnly = Array(makeFirstRun().failures!.prefix(2))
        let moreFailedThanListed = makeFirstRun(counts: counts(total: 3, passed: 0, failed: 3), failures: failuresOfRetriedTestsOnly)
        let countsDoNotAddUp = makeFirstRun(counts: counts(total: 9, passed: 1, failed: 2), failures: failuresOfRetriedTestsOnly)
        let extraFailedTest = makeFirstRun()

        for first in [moreFailedThanListed, countsDoNotAddUp, extraFailedTest] {
            let combined = try #require(combineExpectingEveryTest(first: first, retry: makeRetry()))

            #expect(combined.exitStatus == 65)
        }
    }

    @Test func keepsTheFirstRunsExitStatusWhenItExecutedFewerTestsThanExpectedOrTheCountIsUnknown() throws {
        let screenFailures = Array(makeFirstRun().failures!.prefix(2))
        let eightOfTenTests = makeFirstRun(counts: counts(total: 8, passed: 6, failed: 2), failures: screenFailures)

        for expectedTestCount in [10, nil] {
            let combined = try #require(
                ScreenLookupRetry.combine(
                    first: eightOfTenTests, retry: makeRetry(), retriedTests: retried, expectedTestCount: expectedTestCount))

            #expect(combined.counts?.failed == 0)
            #expect(combined.exitStatus == 65)
        }
        let allTenTests = makeFirstRun(counts: counts(total: 10, passed: 8, failed: 2), failures: screenFailures)
        let combined = try #require(
            ScreenLookupRetry.combine(first: allTenTests, retry: makeRetry(), retriedTests: retried, expectedTestCount: 10))
        #expect(combined.exitStatus == 0)
    }

    @Test func keepsTheRerunsFailuresAndAttachmentsWhenTheRerunFails() throws {
        let rerunFailure = failure("T/A/testTwo()", "XCTAssertTrue failed")
        let retry = makeRetry(
            exitStatus: 65, counts: counts(total: 2, passed: 1, failed: 1), failures: [rerunFailure],
            results: ["T/A/testOne()": .passed, "T/A/testTwo()": .failed],
            attachments: [FailureAttachment(testIdentifier: "A/testTwo()", path: "attachments-retry/two.mp4")])

        let combined = try #require(combineExpectingEveryTest(first: makeFirstRun(), retry: retry))

        #expect(combined.counts == counts(total: 5, passed: 3, failed: 2))
        #expect(combined.failures?.map(\.message) == ["XCTAssertEqual failed", "XCTAssertTrue failed"])
        #expect(
            combined.attachments.map(\.path)
                == ["attachments/real.mp4", "attachments/unknown.mp4", "attachments-retry/two.mp4"])
    }

    @Test func doesNotReadARerunWithoutResultsForEveryRetriedTest() {
        let missingTest = makeRetry(results: ["T/A/testOne()": .passed])
        let totalDiffers = makeRetry(counts: counts(total: 3, passed: 3, failed: 0))
        let noCounts = makeRetry(counts: nil)
        let noFailures = makeRetry(failures: nil)
        let noResults = TestRunResult(
            exitStatus: 0, counts: counts(total: 2, passed: 2, failed: 0), failures: [], caseResults: nil, attachments: [])

        for retry in [missingTest, totalDiffers, noCounts, noFailures, noResults] {
            #expect(combineExpectingEveryTest(first: makeFirstRun(), retry: retry) == nil)
        }
        let fewerFailedThanRetried = makeFirstRun(counts: counts(total: 5, passed: 5, failed: 0))
        #expect(combineExpectingEveryTest(first: fewerFailedThanRetried, retry: makeRetry()) == nil)
    }

    @Test func keepsAnAttachmentWhoseIdentifierFitsMoreThanOneFailedTest() throws {
        let first = makeFirstRun(
            counts: counts(total: 5, passed: 2, failed: 3),
            failures: [
                failure("T/A/testOne()", lookupMessage),
                failure("T/B/testOne()", "XCTAssertEqual failed"),
                failure("T/A/testTwo()", lookupMessage),
            ])
        let ambiguous = FailureAttachment(testIdentifier: "testOne()", path: "attachments/ambiguous.mp4")
        let firstRun = TestRunResult(
            exitStatus: 65, counts: first.counts, failures: first.failures, caseResults: nil, attachments: [ambiguous])

        let combined = try #require(combineExpectingEveryTest(first: firstRun, retry: makeRetry()))

        #expect(combined.attachments == [ambiguous])
    }
}
