import Foundation
import LiveCopyCore

/// One test of a `hidden-ui` job. `name` is "Class/method".
struct HiddenTest: Equatable, Hashable, Sendable {
    let target: String
    let name: String

    /// As `--only` and the results name it: "Target/Class/method".
    var identifier: String { "\(target)/\(name)" }
    /// As XCTest selects it, and as `swift test list` prints it: "Target.Class/method".
    var selector: String { "\(target).\(name)" }
}

/// What one test's process left: the report it wrote and the last picture of its copy.
struct HiddenTestResult: Equatable {
    let test: HiddenTest
    let report: HiddenTestReport
    var pictureFile: URL?
}

/// A test as it was last started on a slot.
struct StartedHiddenTest {
    let test: HiddenTest
    let processID: Int32
    /// The folder of the slot's copy of the app.
    let copyFolder: URL
}

/// What a `hidden-ui` job decides without touching the Mac: the package it builds, the tests it runs and what their
/// results add up to.
enum HiddenUIPlan {
    /// The shared targets that the layer needs, in the order of their dependencies.
    static let layerModules = ["UICore", "XCDriverCore", "LiveCopyCore"]
    static let layerTestFolder = "HiddenUILayer"

    /// The package that compiles each UI test target's sources, unchanged, against the layer. Each test target keeps
    /// its name, so a test is named as `xcodebuild` names it.
    static func packageManifest(testTargets: [String]) throws -> String {
        for target in testTargets {
            guard target.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil, !layerModules.contains(target) else {
                throw CommandLineError.invalidInput(
                    "hidden-ui cannot compile the UI test target \"\(target)\": its name is not a Swift module name")
            }
        }
        let tests = testTargets.map {
            """
                    .testTarget(
                        name: "\($0)", dependencies: ["LiveCopyCore", "UICore", "XCDriverCore"],
                        swiftSettings: [.swiftLanguageMode(.v5)]),
            """
        }
        return """
            // swift-tools-version: 6.2
            import PackageDescription

            let package = Package(
                name: "HiddenUI",
                platforms: [.macOS(.v26)],
                targets: [
                    .target(name: "UICore"),
                    .target(name: "XCDriverCore", dependencies: ["UICore"]),
                    .target(name: "LiveCopyCore", dependencies: ["XCDriverCore"]),
            \(tests.joined(separator: "\n"))
                ],
                swiftLanguageModes: [.v6]
            )

            """
    }

    /// The `.SwiftFileList` of `target` in the intermediates of one configuration folder, such as `Debug`, or nil where
    /// there is none. A workspace also keeps the lists of its builds for other platforms, which are not looked at.
    /// Several lists can remain for one folder, as of an earlier sanitizer build or of a project that is gone. Where
    /// they name different sources, which one this build left cannot be told: its age does not tell, because Xcode
    /// leaves a list that does not change as it is.
    static func findSwiftFileList(of target: String, configurationFolder: String, intermediates: URL) throws -> URL? {
        func contents(of directory: URL) -> [URL] {
            (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        }
        let lists = contents(of: intermediates).filter { $0.pathExtension == "build" }
            // `Objects-normal`, or `Objects-normal-asan` or `-tsan` for a sanitizer build.
            .flatMap { contents(of: $0.appending(path: "\(configurationFolder)/\(target).build")) }
            .filter { $0.lastPathComponent.hasPrefix("Objects-normal") }
            .map { $0.appending(path: "arm64/\(target).SwiftFileList") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        let sourceSets = Set(try lists.map { Set(sourceFiles(fromFileList: try String(contentsOf: $0, encoding: .utf8))) })
        guard sourceSets.count <= 1 else {
            throw CommandLineError.invalidInput(
                "The workspace holds \(lists.count) lists of the sources of \(target) that differ, so the tests to run "
                    + "are not known. Submit again with --clean")
        }
        return lists.first
    }

    /// The source files of a `.SwiftFileList` of a build, which quotes or backslash-escapes what a shell would.
    static func sourceFiles(fromFileList text: String) -> [String] {
        text.split(separator: "\n").map { line in
            var path = ""
            var isEscaped = false
            for character in line.trimmingCharacters(in: CharacterSet(charactersIn: "'\"")) {
                if character == "\\" && !isEscaped {
                    isEscaped = true
                } else {
                    path.append(character)
                    isEscaped = false
                }
            }
            return path
        }
    }

    /// The source with its own path as its location, so that failures and build errors name the client's file and not
    /// the copy in the generated package.
    static func keepingLocation(of source: String, at path: String) -> String {
        let literal = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "#sourceLocation(file: \"\(literal)\", line: 1)\n\(source)"
    }

    /// The tests of `targets` in the output of `swift test list`.
    static func listedTests(in listing: String, targets: [String]) -> [HiddenTest] {
        listing.split(separator: "\n").compactMap { line in
            guard let match = line.wholeMatch(of: /([A-Za-z_][A-Za-z0-9_]*)\.([^\s\/]+\/[^\s\/]+)/),
                targets.contains(String(match.1))
            else { return nil }
            return HiddenTest(target: String(match.1), name: String(match.2))
        }
    }

    /// The tests the job runs, in the order listed: those `only` selects, all when it is empty, without performance
    /// tests unless asked for. A selector that selects nothing is an error, so that no asked test goes missing.
    static func selectTests(_ tests: [HiddenTest], only: [String], includePerformance: Bool) throws -> [HiddenTest] {
        let selectors = only.map { $0.hasSuffix("()") ? String($0.dropLast(2)) : $0 }
        for selector in selectors where !tests.contains(where: { TestPlanning.isSelected($0.identifier, by: selector) }) {
            throw CommandLineError.invalidInput("No UI test matches --only \(selector)")
        }
        let skipped = includePerformance ? [] : TestPlanning.performanceTests(in: tests.map(\.identifier))
        let selected = tests.filter { test in
            let isAsked = selectors.isEmpty || selectors.contains { TestPlanning.isSelected(test.identifier, by: $0) }
            return isAsked && !skipped.contains(test.identifier)
        }
        guard !selected.isEmpty else { throw CommandLineError.invalidInput("The scheme's UI test targets hold no test to run") }
        return selected
    }

    /// What a test's process left, given how it ended: a crash, a hang or a missing report is a failure. `exit` is nil
    /// when the process was stopped for passing the time limit.
    static func judge(_ report: HiddenTestReport?, exit: String?, limitSeconds: Int) -> HiddenTestReport {
        let failed = { (message: String) in
            HiddenTestReport(
                outcome: .failed, failures: [.init(message: message)], wasCopyVisible: report?.wasCopyVisible ?? false)
        }
        guard let exit else { return failed("Stopped after \(limitSeconds) s, the test's time limit: it hung or ran too long") }
        guard var report, !exit.hasPrefix("signal") else {
            return failed("The test's process ended with \(exit) before it gave a result: it crashed")
        }
        // XCTest exits 0 only when the test did not fail, so another exit overrules a report that says it did not.
        guard report.outcome == .failed || exit == "exit 0" else {
            return failed("The test's process ended with \(exit), although its report says \(report.outcome.rawValue)")
        }
        report.adviseKindUI()
        return report
    }

    /// Whether a copy's harness log says that its guard ended it: the copy was visible or in front, or the guard could
    /// not see whether it was.
    static func showsVisibleCopy(harnessLog: String) -> Bool {
        ["FIRED visible-window", "FIRED frontmost", "FIRED window-list-unreadable"].contains(where: harnessLog.contains)
    }

    /// Whether a copy's harness log says that it crashed. The log then holds the backtrace.
    static func showsCrash(harnessLog: String) -> Bool {
        harnessLog.contains("FIRED crash")
    }

    /// A crash fails its test, also when the test did not see it: a copy that quits while its crash record is written
    /// ends with exit 0.
    static func failingForCrash(_ report: HiddenTestReport, harnessLogs: [String]) -> HiddenTestReport {
        guard harnessLogs.contains(where: showsCrash) else { return report }
        var report = report
        report.outcome = .failed
        report.failures.append(
            .init(message: "A hidden copy of the app crashed: its log, with the backtrace, is in the job's crash-logs folder"))
        return report
    }

    /// The job's results. `screenshots` names each failed test's picture relative to the results folder. A selected
    /// test without a result makes the job an error.
    static func summarize(
        _ results: [HiddenTestResult], selected: [HiddenTest], screenshots: [String]
    ) throws -> ResultSummary {
        let reported = Set(results.map(\.test))
        let missing = selected.filter { !reported.contains($0) }
        guard missing.isEmpty, results.count == selected.count else {
            throw CommandLineError.internalFailure(
                "No result for \(missing.count) of \(selected.count) tests: \(missing.map(\.identifier).joined(separator: ", "))")
        }
        func count(_ outcome: HiddenTestReport.Outcome) -> Int { results.count { $0.report.outcome == outcome } }
        let failures = results.filter { $0.report.outcome == .failed }.flatMap { result in
            result.report.failures.map {
                TestFailure(test: result.test.name, target: result.test.target, message: $0.message, file: $0.file, line: $0.line)
            }
        }
        return ResultSummary(
            counts: TestCounts(
                total: results.count, passed: count(.passed), failed: count(.failed), skipped: count(.skipped),
                expectedFailures: 0),
            failures: failures, failureScreenshots: screenshots)
    }

    /// The test that `process` belongs to: its test process, or a copy of the app that the test started.
    static func findTest(of process: RunningProcess, among started: [StartedHiddenTest]) -> HiddenTest? {
        started.first {
            process.pid == $0.processID
                || process.executablePath.hasPrefix($0.copyFolder.resolvingSymlinksInPath().path + "/")
        }?.test
    }

    static func describe(_ counts: TestCounts) -> String {
        "\(counts.failed) failed, \(counts.passed) passed, "
            + "\(counts.skipped) skipped of \(counts.total)"
    }
}
