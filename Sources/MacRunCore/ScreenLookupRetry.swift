import Foundation

/// What one `xcodebuild test-without-building` run left in its result bundle.
struct TestRunResult: Equatable {
    var exitStatus: Int32
    var counts: TestCounts?
    var failures: [TestFailure]
    var attachments: [FailureAttachment]
}

struct ScreenLookupRetryResult: Equatable {
    /// The first run with the retried tests replaced by their re-run.
    var run: TestRunResult
    var retriedTests: [String]
    var failedAgainTests: [String]
    /// False when the re-run produced no usable results; then the first run's failures stand.
    var wasRetryRead: Bool
    var screenIDs: [Int]
}

/// A Screen Sharing connect swaps the Mac's main display, and every later test in that xcodebuild run then
/// fails with "Failed to look up screen N". A new xcodebuild run passes, so those tests are run once more.
enum ScreenLookupRetry {
    private static let messagePrefix = "Failed to look up screen "
    private static let messageMiddle = ": Failed to match screen with displayID "
    private static let displayManagerMarker = "[DisplayManager] Found"

    /// The screen ID of a failure message that is exactly
    /// "Failed to look up screen N: Failed to match screen with displayID N." (the final dot is optional).
    static func screenID(inFailureMessage message: String) -> Int? {
        guard message.hasPrefix(messagePrefix) else { return nil }
        let afterPrefix = message.dropFirst(messagePrefix.count)
        guard let middleRange = afterPrefix.range(of: messageMiddle) else { return nil }
        let screenText = afterPrefix[..<middleRange.lowerBound]
        var displayText = afterPrefix[middleRange.upperBound...]
        if displayText.hasSuffix(".") { displayText = displayText.dropLast() }
        guard isDigits(screenText), isDigits(displayText) else { return nil }
        return Int(screenText)
    }

    /// Tests whose every failure is a screen lookup failure, in the order they first failed. A test that
    /// also failed for another reason, or that has no target to name it by, is not retried.
    static func testsToRetry(in failures: [TestFailure]) -> [String] {
        var orderedTests: [String] = []
        for failure in failures where !orderedTests.contains(failure.test) {
            orderedTests.append(failure.test)
        }
        return orderedTests.filter { test in
            let failuresOfTest = failures.filter { $0.test == test }
            return failuresOfTest.allSatisfy { $0.target != nil && screenID(inFailureMessage: $0.message) != nil }
        }
    }

    static func screenIDs(in failures: [TestFailure]) -> [Int] {
        distinctSorted(failures.compactMap { screenID(inFailureMessage: $0.message) })
    }

    /// Replaces the first run's result for `retriedTests` with the re-run's.
    static func combine(first: TestRunResult, retry: TestRunResult, retriedTests: [String]) -> ScreenLookupRetryResult {
        let screenIDs = screenIDs(in: first.failures + retry.failures)
        guard let firstCounts = first.counts, let retryCounts = retry.counts, retryCounts.total >= retriedTests.count else {
            return ScreenLookupRetryResult(
                run: first, retriedTests: retriedTests, failedAgainTests: retriedTests, wasRetryRead: false,
                screenIDs: screenIDs)
        }
        let failedAgainTests = retriedTests.filter { test in retry.failures.contains { $0.test == test } }
        let combinedCounts = TestCounts(
            total: firstCounts.total,
            passed: firstCounts.passed + retryCounts.passed,
            failed: max(0, firstCounts.failed - retriedTests.count) + retryCounts.failed,
            skipped: firstCounts.skipped + retryCounts.skipped,
            expectedFailures: firstCounts.expectedFailures + retryCounts.expectedFailures
        )
        let combinedRun = TestRunResult(
            exitStatus: combinedCounts.failed == 0 || first.exitStatus == 0 ? retry.exitStatus : first.exitStatus,
            counts: combinedCounts,
            failures: first.failures.filter { !retriedTests.contains($0.test) } + retry.failures,
            attachments: first.attachments.filter { !isAttachment($0, ofAnyOf: retriedTests) } + retry.attachments
        )
        return ScreenLookupRetryResult(
            run: combinedRun, retriedTests: retriedTests, failedAgainTests: failedAgainTests, wasRetryRead: true,
            screenIDs: screenIDs)
    }

    /// The display IDs of the lines xcodebuild prints as "[DisplayManager] Found 1 displays containing rect (...): [26]".
    static func displayIDs(inLog log: String) -> [Int] {
        let ids = log.split(whereSeparator: \.isNewline)
            .filter { $0.contains(displayManagerMarker) }
            .flatMap { idsInTrailingBrackets(of: $0) }
        return distinctSorted(ids)
    }

    // MARK: Text

    static func logLine(retriedCount: Int, screenIDs: [Int]) -> String {
        "Re-ran \(describeTests(retriedCount)) that failed to look up screen \(joinIDs(screenIDs)) (the display changed during the run)"
    }

    static func displayIDsLine(_ displayIDs: [Int]) -> String {
        "Display IDs seen during the run: \(joinIDs(displayIDs))"
    }

    static func warning(
        for retry: ScreenLookupRetryResult, firstBundleName: String, retryBundleName: String, displayIDs: [Int]
    ) -> String {
        var sentences = [
            "\(logLine(retriedCount: retry.retriedTests.count, screenIDs: retry.screenIDs)): \(retry.retriedTests.joined(separator: ", "))."
        ]
        sentences.append(describeOutcome(of: retry))
        if displayIDs.count > 1 { sentences.append("\(displayIDsLine(displayIDs)).") }
        sentences.append(
            "Counts, failures and failure screenshots combine both runs, the re-run replacing the first run for those tests."
                + " Both result bundles are kept: \(firstBundleName) (first run), \(retryBundleName) (re-run).")
        return sentences.joined(separator: " ")
    }

    // MARK: Helpers

    private static func describeOutcome(of retry: ScreenLookupRetryResult) -> String {
        guard retry.wasRetryRead else { return "The re-run's results could not be read, so the first run's failures stand." }
        let passedCount = retry.retriedTests.count - retry.failedAgainTests.count
        guard !retry.failedAgainTests.isEmpty else { return "After the re-run, \(passedCount) passed." }
        return "After the re-run, \(passedCount) passed and \(retry.failedAgainTests.count) failed again: "
            + "\(retry.failedAgainTests.joined(separator: ", "))."
    }

    private static func describeTests(_ count: Int) -> String {
        count == 1 ? "1 test" : "\(count) tests"
    }

    private static func joinIDs(_ ids: [Int]) -> String {
        ids.map(String.init).joined(separator: ", ")
    }

    private static func distinctSorted(_ ids: [Int]) -> [Int] {
        Array(Set(ids)).sorted()
    }

    private static func isDigits(_ text: Substring) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func idsInTrailingBrackets(of line: Substring) -> [Int] {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasSuffix("]"), let openingBracket = trimmed.lastIndex(of: "[") else { return [] }
        let inside = trimmed[trimmed.index(after: openingBracket)..<trimmed.index(before: trimmed.endIndex)]
        return inside.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// The manifest names a test as the failure does, or without the leading target.
    private static func isAttachment(_ attachment: FailureAttachment, ofAnyOf tests: [String]) -> Bool {
        guard let identifier = attachment.testIdentifier else { return false }
        return tests.contains { $0 == identifier || $0.hasSuffix("/\(identifier)") }
    }
}
