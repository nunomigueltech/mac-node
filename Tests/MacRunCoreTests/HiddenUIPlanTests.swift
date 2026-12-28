import Foundation
import LiveCopyCore
import Testing

@testable import MacRunCore

struct HiddenUIPlanTests {
    private let tests = [
        HiddenTest(target: "AppUITests", name: "AlphaUITests/testOpens"),
        HiddenTest(target: "AppUITests", name: "AlphaUITests/testScrollingPerformance"),
        HiddenTest(target: "AppUITests", name: "BetaUITests/testTicks"),
    ]

    @Test(arguments: ["App UI Tests", "UICore"])
    func refusesATargetThatCannotBeAModule(target: String) {
        #expect(throws: CommandLineError.self) { try HiddenUIPlan.packageManifest(testTargets: [target]) }
    }

    @Test func readsEscapedAndQuotedPathsOfAFileList() {
        let list = "/a/My\\ App/One.swift\n'/a/Two.swift'\n"

        #expect(HiddenUIPlan.sourceFiles(fromFileList: list) == ["/a/My App/One.swift", "/a/Two.swift"])
    }

    /// Writes a list of an app project's UI test target; `folder` is below the project's intermediates.
    private func writeFileList(_ sources: String, in folder: String, under intermediates: URL) throws {
        let list = intermediates.appending(path: "\(folder)/arm64/AppUITests.SwiftFileList")
        try FileManager.default.createDirectory(at: list.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(sources.utf8).write(to: list)
    }

    private func findFileList(under intermediates: URL) throws -> URL? {
        try HiddenUIPlan.findSwiftFileList(of: "AppUITests", configurationFolder: "Debug", intermediates: intermediates)
    }

    @Test func takesTheFileListOfTheConfigurationThatWasBuilt() throws {
        let intermediates = FileManager.default.temporaryDirectory.appending(path: "intermediates-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: intermediates) }
        let normal = "App.build/Debug/AppUITests.build/Objects-normal"
        try writeFileList("/a/One.swift\n/a/Two.swift\n", in: normal, under: intermediates)
        try writeFileList(
            "/a/Gone.swift\n", in: "App.build/Debug-iphonesimulator/AppUITests.build/Objects-normal", under: intermediates)
        // A second list of the same sources, in another order.
        try writeFileList("/a/Two.swift\n/a/One.swift\n", in: normal + "-asan", under: intermediates)

        let list = try #require(try findFileList(under: intermediates))

        #expect(try String(contentsOf: list, encoding: .utf8).contains("/a/One.swift"))
    }

    @Test(arguments: [
        "Old.build/Debug/AppUITests.build/Objects-normal", "App.build/Debug/AppUITests.build/Objects-normal-tsan",
    ])
    func refusesFileListsThatNameDifferentSources(second: String) throws {
        let intermediates = FileManager.default.temporaryDirectory.appending(path: "intermediates-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: intermediates) }
        try writeFileList("/a/One.swift\n", in: "App.build/Debug/AppUITests.build/Objects-normal", under: intermediates)
        try writeFileList("/a/One.swift\n/a/Two.swift\n", in: second, under: intermediates)

        #expect(throws: CommandLineError.self) { try findFileList(under: intermediates) }
    }

    @Test func listsOnlyTheTestsOfTheUITargets() {
        let listing = "AppUITests.AlphaUITests/testOpens\nOtherTests.OtherTests/testX\nBuilding for debugging...\n"

        #expect(HiddenUIPlan.listedTests(in: listing, targets: ["AppUITests"]) == [tests[0]])
    }

    @Test func selectsEveryTestButThePerformanceOnes() throws {
        let selected = try HiddenUIPlan.selectTests(tests, only: [], includePerformance: false)

        #expect(selected == [tests[0], tests[2]])
    }

    @Test(arguments: ["AppUITests/BetaUITests", "AppUITests/BetaUITests/testTicks()"])
    func selectsAClassOrAMethod(selector: String) throws {
        #expect(try HiddenUIPlan.selectTests(tests, only: [selector], includePerformance: false) == [tests[2]])
    }

    @Test func refusesASelectorThatSelectsNothing() {
        #expect(throws: CommandLineError.self) {
            try HiddenUIPlan.selectTests(tests, only: ["AppUITests/BetaUITests", "AppUITests/Typo"], includePerformance: false)
        }
    }

    @Test func countsEachOutcomeAndListsTheFailures() throws {
        let results = [
            HiddenTestResult(test: tests[0], report: HiddenTestReport(outcome: .passed)),
            HiddenTestResult(test: tests[1], report: HiddenTestReport(outcome: .skipped)),
            HiddenTestResult(
                test: tests[2], report: HiddenTestReport(outcome: .failed, failures: [.init(message: "no button")])),
        ]

        let summary = try HiddenUIPlan.summarize(results, selected: tests, screenshots: [])

        #expect(summary.counts == TestCounts(total: 3, passed: 1, failed: 1, skipped: 1, expectedFailures: 0))
        #expect(summary.failures.map(\.test) == [tests[2].name])
    }

    @Test func isAnErrorWhenASelectedTestHasNoResult() {
        let results = [HiddenTestResult(test: tests[0], report: HiddenTestReport(outcome: .passed))]

        #expect(throws: CommandLineError.self) { try HiddenUIPlan.summarize(results, selected: tests, screenshots: []) }
    }

    @Test(arguments: [HiddenTestReport.Outcome.passed, .skipped])
    func failsAPassedOrSkippedReportOfAProcessThatFailed(outcome: HiddenTestReport.Outcome) {
        let judged = HiddenUIPlan.judge(HiddenTestReport(outcome: outcome), exit: "exit 1", limitSeconds: 5)

        #expect(judged.outcome == .failed)
    }

    @Test(arguments: [
        ("GUARD FIRED visible-window alpha=1.000", true), ("GUARD FIRED frontmost", true),
        ("GUARD FIRED window-list-unreadable", true), ("GUARD FIRED crash signal=11", false), ("END parent gone", false),
    ])
    func readsFromTheGuardsLogWhetherACopyWasVisible(line: String, wasVisible: Bool) {
        #expect(HiddenUIPlan.showsVisibleCopy(harnessLog: "start\n\(line)\n") == wasVisible)
    }

    @Test(arguments: [("GUARD FIRED crash signal=10", true), ("GUARD FIRED frontmost", false), ("END parent gone", false)])
    func readsFromTheGuardsLogWhetherACopyCrashed(line: String, hasCrashed: Bool) {
        #expect(HiddenUIPlan.showsCrash(harnessLog: "start\n\(line)\n") == hasCrashed)
    }

    @Test(arguments: [("GUARD FIRED crash signal=11", true), ("END parent gone", false)])
    func failsAPassedTestOnlyWhenACopyOfItCrashed(line: String, hasCrashed: Bool) {
        let report = HiddenUIPlan.failingForCrash(
            HiddenTestReport(outcome: .passed), harnessLogs: ["start\n", "start\n\(line)\n"])

        #expect(report.outcome == (hasCrashed ? .failed : .passed))
        #expect(report.failures.isEmpty != hasCrashed)
    }

    @Test func leavesTheBacktraceAndHeartbeatsOutOfTheLogsTail() throws {
        let log = FileManager.default.temporaryDirectory.appending(path: "harness-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: log) }
        let lines = [
            "HARNESS AUDIT started", "GUARD utc=1 beat samples=2", "GUARD FIRED crash signal=11",
            "GUARD CRASH address 0x40", "GUARD CRASH frame 0x1",
        ]
        try Data(lines.joined(separator: "\n").utf8).write(to: log)

        #expect(CopyLaunch.tail(of: log) == "HARNESS AUDIT started | GUARD FIRED crash signal=11")
    }

    @Test func keepsATestsOwnYesAndDropsThePreferenceWithItsValue() throws {
        let arguments = try CopyLaunch.arguments(forTestLaunch: [
            "-ApplePersistenceIgnoreState", "YES", "--clean-store", "-Verbose", "YES",
        ])

        #expect(arguments == CopyLaunch.arguments(fixture: nil) + ["-Verbose", "YES"])
    }

    @Test(arguments: [(String?.none, true), ("signal 11", true), ("exit 1", true), ("exit 0", false)])
    func failsATestWhoseProcessDidNotEndWellEvenWithAPassingReport(exit: String?, isOverruled: Bool) {
        let report = HiddenTestReport(outcome: .passed)

        let judged = HiddenUIPlan.judge(report, exit: exit, limitSeconds: 5)

        #expect((judged.outcome == .failed) == isOverruled)
    }

    @Test func failsATestThatLeftNoReport() {
        #expect(HiddenUIPlan.judge(nil, exit: "exit 0", limitSeconds: 5).outcome == .failed)
    }

    @Test func saysToUseTheUIKindForWhatTheHarnessRefuses() {
        let report = HiddenTestReport(
            outcome: .failed, failures: [.init(message: "A drag would move the window; a live app cannot")])

        let judged = HiddenUIPlan.judge(report, exit: "exit 1", limitSeconds: 5)

        #expect(judged.failures.first?.message.hasSuffix(HiddenTestReport.useKindUI) == true)
    }

    @Test func wordsWhatTheHarnessSaysForATestResult() {
        let refusal = "The app asked something in a dialog that a live app cannot show. "
            + "The app may show no further dialog: start a new session"
        let report = HiddenTestReport(outcome: .failed, failures: [.init(message: refusal)])

        let judged = HiddenUIPlan.judge(report, exit: "exit 1", limitSeconds: 5)

        #expect(judged.failures.map(\.message) == [
            "The app asked something in a dialog that a hidden copy cannot show. "
                + "Not supported in a hidden copy. Run this test with kind ui.",
        ])
    }

    @Test func givesATestNoLiveSessionAdviceWhenItsCopyExited() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // No process reads the pipe, as after a crash.
        let files = CopyFiles(
            requestFIFO: directory.appending(path: "fifo"), replyFile: directory.appending(path: "replies"),
            harnessLog: directory.appending(path: "log"))
        let exited = #expect(throws: LiveCopyError.self) {
            try LiveCopyPipe(files: files).exchange(.hello, timeoutSeconds: 1)
        }
        var report = HiddenTestReport(outcome: .failed, failures: [.init(message: "\(try #require(exited))")])

        report.adviseKindUI()

        #expect(report.failures.map(\.message) == ["The hidden copy of the app has exited"])
    }

    @Test func namesTheClientsFileInACopiedSource() {
        let copied = HiddenUIPlan.keepingLocation(of: "let one = 1\n", at: "/src/A \"B\".swift")

        #expect(copied == "#sourceLocation(file: \"/src/A \\\"B\\\".swift\", line: 1)\nlet one = 1\n")
    }

    @Test func refusesALaunchThatCouldOpenARealLibrary() {
        #expect(throws: LiveCopyError.self) { try CopyLaunch.arguments(forTestLaunch: ["-AppleLanguages", "(de)"]) }
    }

    @Test func givesALaunchThatNamesOnlyAKeptStoreAnEmptyStoreToo() throws {
        let arguments = try CopyLaunch.arguments(forTestLaunch: ["--kept-store=again"])

        #expect(arguments == CopyLaunch.arguments(fixture: nil) + ["--kept-store=again"])
    }

    @Test func startsACopyWithTheTestsOwnArgumentsAfterThePreparedData() throws {
        let arguments = try CopyLaunch.arguments(forTestLaunch: [
            "-ApplePersistenceIgnoreState", "YES", "--fixture=plan", "--wide",
        ])

        #expect(arguments == CopyLaunch.arguments(fixture: "plan") + ["--wide"])
    }

    @Test(arguments: [(71, "/tmp/elsewhere/xctest"), (99, "/tmp/stage/uitest-slot-2/App.app/Contents/MacOS/App")])
    func findsTheTestOfAProcessByItsTestProcessOrItsCopy(pid: Int32, executablePath: String) {
        let started = [(70, "uitest-slot-1"), (71, "uitest-slot-2")].map { processID, slot in
            StartedHiddenTest(
                test: HiddenTest(target: "T", name: "C/\(slot)"), processID: Int32(processID),
                copyFolder: URL(filePath: "/tmp/stage/\(slot)"))
        }
        let process = RunningProcess(name: "p", pid: pid, executablePath: executablePath)

        #expect(HiddenUIPlan.findTest(of: process, among: started)?.name == "C/uitest-slot-2")
    }
}
