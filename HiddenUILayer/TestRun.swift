// XCUITest's names, backed by a hidden copy of the app. Carrel Writer's UI test files compile against these
// unchanged. What is not declared here does not compile; what is declared but unsupported fails the test.
import AppKit
import LiveCopyCore
import XCTest

class XCTestCase: XCTest::XCTestCase {
    override func invokeTest() {
        HiddenTestRun.exitWithParent()
        HiddenTestRun.failures = []
        super.invokeTest()
        // A failure of the finish itself must not stop the test before its report is written.
        continueAfterFailure = true
        HiddenTestRun.finishCopies()
        HiddenTestRun.writeReport(HiddenTestRun.outcome(of: testRun))
    }

    /// Keeps each failure for the report, which only this process knows.
    override func record(_ issue: XCTIssue) {
        // A failure that no line of the test's caused names none, not one of the layer's.
        let location = issue.sourceCodeContext.location.flatMap {
            HiddenTestRun.isTestSource($0.fileURL) ? $0 : nil
        }
        HiddenTestRun.failures.append(.init(
            message: issue.compactDescription, file: location?.fileURL.path, line: location?.lineNumber))
        super.record(issue)
    }
}

enum HiddenTestRun {
    static let environment = ProcessInfo.processInfo.environment
    nonisolated(unsafe) static var apps: [XCUIApplication] = []
    nonisolated(unsafe) static var failures: [HiddenTestReport.Failure] = []
    nonisolated(unsafe) static var isAuditSkipped = false
    nonisolated(unsafe) static var wasCopyVisible = false
    nonisolated(unsafe) private static var parentWatch: DispatchSourceProcess?

    static func isTestSource(_ file: URL) -> Bool {
        file.pathExtension == "swift" && !file.lastPathComponent.hasPrefix("HiddenUILayer-")
    }

    /// The folder of this test's files.
    static var folder: URL { URL(filePath: environment[HiddenTestEnvironment.folder]!) }

    /// Without `mac-run` nobody enforces the time limit or reads the report, and the copy ends with this process.
    static func exitWithParent() {
        guard parentWatch == nil else { return }
        let parent = getppid()
        let watch = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
        watch.setEventHandler { _exit(1) }
        watch.resume()
        parentWatch = watch
        // The runner may have ended before the watch began; the parent is then another process.
        if let runner = environment[HiddenTestEnvironment.runnerProcessID], pid_t(runner) != parent { _exit(1) }
    }

    /// Ends every copy the test launched.
    static func finishCopies() {
        for app in apps {
            app.copy?.finish()
            app.copy = nil
        }
        apps = []
    }

    static func outcome(of testRun: XCTestRun?) -> HiddenTestReport.Outcome {
        if testRun == nil || testRun?.totalFailureCount != 0 { return .failed }
        if testRun?.hasBeenSkipped == true { return .skipped }
        return isAuditSkipped ? .incomplete : .passed
    }

    static func writeReport(_ outcome: HiddenTestReport.Outcome) {
        let report = HiddenTestReport(
            outcome: outcome, reason: outcome == .incomplete ? "accessibility audit not run" : nil, failures: failures,
            wasCopyVisible: wasCopyVisible)
        do {
            try JSONEncoder().encode(report).write(
                to: folder.appending(path: HiddenTestReport.fileName), options: .atomic)
        } catch {
            print("Cannot write the report: \(error)")
        }
    }

    /// What a hidden copy cannot do fails the test; it never passes silently.
    static func failUnsupported(_ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTFail(HiddenTestReport.describeUnsupported(what), file: file, line: line)
    }
}
