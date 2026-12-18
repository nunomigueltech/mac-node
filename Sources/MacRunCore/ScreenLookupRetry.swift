import Foundation

/// A Screen Sharing connect swaps the Mac's main display, and every later test in that xcodebuild run then
/// fails with "Failed to look up screen N". A new xcodebuild run passes, so those tests are run once more.
enum ScreenLookupRetry {
    // Computed, because a stored Regex is not Sendable.
    private static var failureMessage: Regex<(Substring, Substring)> {
        #/Failed to look up screen ([0-9]+): Failed to match screen with displayID [0-9]+\.?/#
    }

    /// Only a line that lists exactly one display says which display the run was on.
    private static var displayManagerLine: Regex<(Substring, Substring)> {
        #/.*\[DisplayManager\] Found .*: \[([0-9]+)\]\s*/#
    }

    /// The screen ID of a failure message that is exactly
    /// "Failed to look up screen N: Failed to match screen with displayID N." (the final dot is optional).
    static func screenID(inFailureMessage message: String) -> Int? {
        message.wholeMatch(of: failureMessage).flatMap { Int($0.1) }
    }

    /// Tests whose every failure is a screen lookup failure, in the order they first failed. A test that
    /// also failed for another reason, or that has no target to name it by, is not retried.
    static func testsToRetry(in failures: [TestFailure]) -> [String] {
        let disqualifiedTests = Set(
            failures.filter { $0.target == nil || screenID(inFailureMessage: $0.message) == nil }.map(\.test))
        var seenTests = Set<String>()
        return failures.map(\.test).filter { !disqualifiedTests.contains($0) && seenTests.insert($0).inserted }
    }

    static func screenIDs(in failures: [TestFailure]) -> [Int] {
        distinctSorted(failures.compactMap { screenID(inFailureMessage: $0.message) })
    }

    /// The display IDs of the lines xcodebuild prints as "[DisplayManager] Found 1 displays containing rect (...): [26]".
    static func displayIDs(inLog log: String) -> [Int] {
        let ids = log.split(whereSeparator: \.isNewline).compactMap { line in
            line.wholeMatch(of: displayManagerLine).flatMap { Int($0.1) }
        }
        return distinctSorted(ids)
    }

    // MARK: Combining

    /// The first run with `retriedTests` replaced by their re-run, or nil when the re-run cannot be trusted
    /// to stand for them: then the first run stands. The retry's exit status replaces the first run's only
    /// when the retried tests explain every failure of the first run and the first run executed every test
    /// it was expected to (a bundle that did not load leaves its tests out of `total`).
    static func combine(
        first: TestRunResult, retry: TestRunResult, retriedTests: [String], expectedTestCount: Int?
    ) -> TestRunResult? {
        guard let firstCounts = first.counts, let firstFailures = first.failures,
            let retryCounts = retry.counts, let retryFailures = retry.failures, let retryResults = retry.caseResults,
            retryCounts.total == retriedTests.count,
            retriedTests.allSatisfy({ retryResults[$0] != nil })
        else { return nil }
        let failedCount = firstCounts.failed - retriedTests.count + retryCounts.failed
        guard failedCount >= 0 else { return nil }

        let firstFailedTests = Set(firstFailures.map(\.test))
        let isEveryFirstFailureRetried = firstFailedTests == Set(retriedTests)
            && firstCounts.failed == retriedTests.count && isConsistent(firstCounts)
            && firstCounts.total == expectedTestCount
        return TestRunResult(
            exitStatus: isEveryFirstFailureRetried ? retry.exitStatus : first.exitStatus,
            counts: TestCounts(
                total: firstCounts.total,
                passed: firstCounts.passed + retryCounts.passed,
                failed: failedCount,
                skipped: firstCounts.skipped + retryCounts.skipped,
                expectedFailures: firstCounts.expectedFailures + retryCounts.expectedFailures),
            failures: firstFailures.filter { !retriedTests.contains($0.test) } + retryFailures,
            caseResults: first.caseResults.map { $0.merging(retryResults) { _, retried in retried } },
            attachments: first.attachments.filter {
                !isAttachment($0, ofRetriedAmong: retriedTests, firstFailedTests: firstFailedTests)
            } + retry.attachments)
    }

    private static func isConsistent(_ counts: TestCounts) -> Bool {
        counts.total == counts.passed + counts.failed + counts.skipped + counts.expectedFailures
    }

    /// The manifest names a test as the failure does, or without the leading target. An identifier that fits
    /// more than one failed test could belong to a test that is not retried, so its attachment is kept.
    private static func isAttachment(
        _ attachment: FailureAttachment, ofRetriedAmong retriedTests: [String], firstFailedTests: Set<String>
    ) -> Bool {
        guard let identifier = attachment.testIdentifier else { return false }
        let namedTests = firstFailedTests.filter { $0 == identifier || $0.hasSuffix("/\(identifier)") }
        guard namedTests.count == 1, let namedTest = namedTests.first else { return false }
        return retriedTests.contains(namedTest)
    }

    // MARK: Text

    static func logLine(retriedCount: Int, screenIDs: [Int]) -> String {
        "Re-ran \(describeTests(retriedCount)) that failed to look up screen \(joinIDs(screenIDs)) (the display changed during the run)"
    }

    static func unreadLogLine(retriedCount: Int) -> String {
        "The re-run of \(describeTests(retriedCount)) could not be read; the first run stands"
    }

    static func displayIDsLine(_ displayIDs: [Int]) -> String {
        "Display IDs seen during the run: \(joinIDs(displayIDs))"
    }

    static func warning(
        retriedTests: [String], retryResults: [String: TestCaseResult], screenIDs: [Int], bundles: BundleNames
    ) -> String {
        let passedCount = retriedTests.filter { retryResults[$0] == .passed }.count
        let skippedCount = retriedTests.filter { retryResults[$0] == .skipped }.count
        let failedAgainTests = retriedTests.filter { ![.passed, .skipped].contains(retryResults[$0]) }
        var sentences = [
            "\(logLine(retriedCount: retriedTests.count, screenIDs: screenIDs)): \(retriedTests.joined(separator: ", ")).",
            "After the re-run: \(passedCount) passed, \(failedAgainTests.count) failed again, \(skippedCount) skipped.",
        ]
        if !failedAgainTests.isEmpty { sentences.append("Failed again: \(failedAgainTests.joined(separator: ", ")).") }
        sentences.append(bundles.pointer)
        return sentences.joined(separator: " ")
    }

    static func unreadWarning(retriedTests: [String], bundles: BundleNames) -> String {
        "\(unreadLogLine(retriedCount: retriedTests.count)): \(retriedTests.joined(separator: ", ")). \(bundles.pointer)"
    }

    struct BundleNames {
        let firstRun: String
        let retry: String

        var pointer: String {
            "Result bundles: \(firstRun) (first run), \(retry) (re-run); see docs/mac-run.md#screen-lookup-re-run."
        }
    }

    // MARK: Helpers

    private static func describeTests(_ count: Int) -> String {
        count == 1 ? "1 test" : "\(count) tests"
    }

    private static func joinIDs(_ ids: [Int]) -> String {
        ids.map(String.init).joined(separator: ", ")
    }

    private static func distinctSorted(_ ids: [Int]) -> [Int] {
        Array(Set(ids)).sorted()
    }
}
