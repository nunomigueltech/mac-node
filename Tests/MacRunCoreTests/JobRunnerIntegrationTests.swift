import Foundation
import Testing

@testable import MacRunCore

private let isIntegrationEnabled = ProcessInfo.processInfo.environment["MAC_RUN_INTEGRATION"] == "1"

private let fixturesDirectory = URL(filePath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appending(path: "fixtures", directoryHint: .isDirectory)

private struct IntegrationRun {
    let outcome: JobOutcome
    let exitCode: Int32
    let counts: TestCounts?
    let xunitFiles: [String]
    let log: String
}

/// Runs the real tools on a copy of the fixtures in a throwaway root, and always removes the root.
private func runJob(
    action: JobAction,
    platform: Platform,
    kind: TestKind? = nil,
    subdirectory: String
) throws -> IntegrationRun {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let paths = makeTestPaths(root: root)
    let workspaces = WorkspaceStore(paths: paths)
    let workspaceID = try workspaces.initialize(sourcePath: "/integration/\(UUID().uuidString)", branch: nil, now: Date())
    let layout = workspaces.layout(for: workspaceID)
    try FileManager.default.removeItem(at: layout.sourceDirectory)
    try FileManager.default.copyItem(at: fixturesDirectory, to: layout.sourceDirectory)

    let request = JobRequest(
        workspaceID: workspaceID.rawValue, action: action, platform: platform, kind: kind,
        subdir: subdirectory, workspaceFile: nil, project: nil, scheme: nil, device: nil, only: [],
        includePerformance: false, client: .ci, lockWaitSeconds: 600, submittedAt: Date())
    let store = JobStore(paths: paths)
    let id = try store.create(request, now: Date())

    let exitCode = JobRunner(paths: paths).run(id)

    let resultsDirectory = layout.resultsDirectory(for: id)
    let summary = try ContractJSON.read(ResultSummary.self, from: resultsDirectory.appending(path: "summary.json"))
    let xunitFiles = (try? FileManager.default.contentsOfDirectory(atPath: resultsDirectory.path))?
        .filter { $0.hasPrefix("xunit") }
        .compactMap { try? String(contentsOf: resultsDirectory.appending(path: $0), encoding: .utf8) } ?? []
    let result = try #require(try store.readResult(id))
    return IntegrationRun(
        outcome: result.outcome,
        exitCode: exitCode,
        counts: summary.counts,
        xunitFiles: xunitFiles,
        log: try store.readLog(id, fromOffset: 0, maxBytes: Int.max).text
    )
}

/// The iOS tests run on pool copies, so they need builder's device set relocated to /Volumes/Build/sims/Devices
/// and 'mac-run sims-setup' run first (see docs/mac-run.md, "Simulator pool").
@Suite(.serialized, .enabled(if: isIntegrationEnabled, "set MAC_RUN_INTEGRATION=1 to run the real Xcode tools"))
struct JobRunnerIntegrationTests {
    @Test func macOSBuildOfTheFixtureAppPasses() throws {
        let run = try runJob(action: .build, platform: .macos, subdirectory: "MacNodeFixture")

        print("integration macOS build: \(run.outcome.rawValue), counts \(String(describing: run.counts))")
        #expect(run.outcome == .passed, Comment(rawValue: run.log))
        #expect(run.exitCode == 0)
        #expect(run.counts == nil)
    }

    @Test func packageTestsSkipThePerformanceTest() throws {
        let run = try runJob(action: .test, platform: .macos, kind: .package, subdirectory: "FixtureKit")

        print("integration package test: \(run.outcome.rawValue), counts \(String(describing: run.counts))")
        #expect(run.outcome == .passed, Comment(rawValue: run.log))
        #expect(run.counts?.total ?? 0 > 0)
        #expect(run.xunitFiles.isEmpty == false)
        #expect(run.xunitFiles.contains { $0.contains("testGreetingPerformance") } == false)
    }

    @Test func iosUnitTestsPass() throws {
        let run = try runJob(action: .test, platform: .iosSimulator, kind: .unit, subdirectory: "MacNodeFixture")

        print("integration iOS unit: \(run.outcome.rawValue), counts \(String(describing: run.counts))")
        #expect(run.outcome == .passed, Comment(rawValue: run.log))
        #expect(run.counts?.total == 2)
    }

    @Test func iosUITestsSkipTheLaunchPerformanceTest() throws {
        let run = try runJob(action: .test, platform: .iosSimulator, kind: .ui, subdirectory: "MacNodeFixture")

        print("integration iOS ui: \(run.outcome.rawValue), counts \(String(describing: run.counts))")
        #expect(run.outcome == .passed, Comment(rawValue: run.log))
        #expect(run.counts?.total == 1)
    }
}
