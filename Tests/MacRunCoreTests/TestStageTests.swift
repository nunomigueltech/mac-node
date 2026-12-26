import Foundation
import Testing

@testable import MacRunCore

private let gigabyte = 1_000_000_000

private func stage(_ id: String, gigabytes: Int, ageRank: Int) -> StageSnapshot {
    StageSnapshot(
        workspaceID: id, bytes: gigabytes * gigabyte, lastUsedAt: Date(timeIntervalSince1970: Double(ageRank) * 1_000),
        isJobLockHeld: false)
}

@Suite struct TestStagePlannerTests {
    @Test func proceedsWithoutEvictionWhenSpaceAndCapAllowIt() {
        let plan = TestStagePlanner.plan(
            productBytes: 1 * gigabyte, currentStageBytes: 0, freeBytes: 100 * gigabyte,
            otherStages: [stage("a", gigabytes: 5, ageRank: 1)])

        #expect(plan == .proceed(evicting: []))
    }

    @Test func evictsLeastRecentlyUsedFirstUntilTheFloorHolds() {
        let others = [
            stage("newest", gigabytes: 3, ageRank: 30), stage("oldest", gigabytes: 3, ageRank: 10),
            stage("middle", gigabytes: 3, ageRank: 20),
        ]

        let plan = TestStagePlanner.plan(
            productBytes: 5 * gigabyte, currentStageBytes: 0, freeBytes: 23 * gigabyte, otherStages: others)

        // 23 - 5 = 18 GB is below 20; one 3 GB eviction gives 21.
        #expect(plan == .proceed(evicting: ["oldest"]))
    }

    @Test func evictsSeveralStagesInOrderWhenOneIsNotEnough() {
        let others = [stage("b", gigabytes: 2, ageRank: 2), stage("a", gigabytes: 2, ageRank: 1)]

        let plan = TestStagePlanner.plan(
            productBytes: 3 * gigabyte, currentStageBytes: 0, freeBytes: 20 * gigabyte, otherStages: others)

        #expect(plan == .proceed(evicting: ["a", "b"]))
    }

    @Test func countsWhatStaysOfItsOwnStageTowardsTheCap() {
        let plan = TestStagePlanner.plan(
            productBytes: 8 * gigabyte, currentStageBytes: 0, keptStageBytes: 8 * gigabyte, freeBytes: 100 * gigabyte,
            otherStages: [stage("a", gigabytes: 5, ageRank: 1)])

        #expect(plan == .proceed(evicting: ["a"]))
    }

    @Test func evictsUntilTheTotalCapHolds() {
        let others = [stage("old", gigabytes: 10, ageRank: 1), stage("new", gigabytes: 8, ageRank: 2)]

        let plan = TestStagePlanner.plan(
            productBytes: 5 * gigabyte, currentStageBytes: 5 * gigabyte, freeBytes: 500 * gigabyte, otherStages: others)

        // 5 + 18 = 23 GB is over the 20 GB cap; without "old" it is 13 GB.
        #expect(plan == .proceed(evicting: ["old"]))
    }

    @Test func unusedStageCountsAsOldest() {
        let neverUsed = StageSnapshot(
            workspaceID: "never", bytes: 4 * gigabyte, lastUsedAt: .distantPast, isJobLockHeld: false)

        let plan = TestStagePlanner.plan(
            productBytes: 4 * gigabyte, currentStageBytes: 0, freeBytes: 22 * gigabyte,
            otherStages: [stage("used", gigabytes: 4, ageRank: 1), neverUsed])

        #expect(plan == .proceed(evicting: ["never"]))
    }

    @Test func refusesWithTheFreeSpaceTheFloorAndTheFixWhenEvictingEverythingIsNotEnough() {
        let plan = TestStagePlanner.plan(
            productBytes: 1_200_000_000, currentStageBytes: 0, freeBytes: 12_300_000_000,
            otherStages: [stage("a", gigabytes: 1, ageRank: 1)])

        #expect(
            plan == .refuse(
                "The internal disk has 12.3 GB free; staging 1.2 GB of test products would leave less than the "
                    + "20 GB minimum. Free space on the Mac's internal disk, then retry."))
    }

    @Test func refusesAProductBiggerThanTheCapOnItsOwn() {
        let plan = TestStagePlanner.plan(
            productBytes: 21 * gigabyte, currentStageBytes: 0, freeBytes: 500 * gigabyte, otherStages: [])

        guard case .refuse(let message) = plan else {
            Issue.record("Expected a refusal, got \(plan)")
            return
        }
        #expect(message.contains("21 GB"))
        #expect(message.contains("20 GB"))
    }

    @Test func creditsTheBytesAlreadyInThisWorkspacesStage() {
        let free = 22 * gigabyte

        let firstRun = TestStagePlanner.plan(
            productBytes: 5 * gigabyte, currentStageBytes: 0, freeBytes: free,
            otherStages: [stage("a", gigabytes: 1, ageRank: 1)])
        let incrementalRun = TestStagePlanner.plan(
            productBytes: 5 * gigabyte, currentStageBytes: 5 * gigabyte, freeBytes: free,
            otherStages: [stage("a", gigabytes: 1, ageRank: 1)])

        #expect(firstRun == .refuse("The internal disk has 22 GB free; staging 5 GB of test products would leave less than the 20 GB minimum. Free space on the Mac's internal disk, then retry."))
        #expect(incrementalRun == .proceed(evicting: []))
    }
}

@Suite struct StageFoldersTests {
    @Test func ignoresTheSessionsFolderAndOtherNamesThatAreNotWorkspaceIds() throws {
        let base = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: base) }
        let paths = makeTestPaths(root: base.appending(path: "mac-test", directoryHint: .isDirectory))
        let workspaceID = WorkspaceID.forSourcePath("/src/app")
        let stage = paths.stageRoot.appending(path: workspaceID.rawValue, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        try Data("product".utf8).write(to: stage.appending(path: "App"))
        let sessionFolder = paths.sessionStageDirectory(id: "20261214-093000-a1b2c3")
        try FileManager.default.createDirectory(at: sessionFolder, withIntermediateDirectories: true)
        try Data(count: 100_000).write(to: sessionFolder.appending(path: "app-output.log"))

        let stages = try StageFolders.read(paths: paths)

        #expect(stages.map(\.workspaceID) == [workspaceID.rawValue])
        #expect(try InternalDisk.readStageBytes(paths: paths) == stages[0].bytes)
    }
}
