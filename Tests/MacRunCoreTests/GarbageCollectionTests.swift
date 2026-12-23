import Foundation
import Testing

@testable import MacRunCore

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let secondsPerDay: TimeInterval = 86_400
private let gigabyte = 1_000_000_000
private let plentyOfFreeBytes = 500 * gigabyte

private func daysAgo(_ days: Double) -> Date {
    now.addingTimeInterval(-days * secondsPerDay)
}

private func makeJobID(_ number: Int) -> String {
    String(format: "20261101-1000%02d-aaaaaa", number)
}

private func makeResultsFolder(
    _ number: Int, bytes: Int = 10, outcome: JobOutcome? = .passed, finishedDaysAgo: Double = 20
) -> ResultsFolderSnapshot {
    ResultsFolderSnapshot(
        jobID: makeJobID(number), bytes: bytes, outcome: outcome, finishedAt: daysAgo(finishedDaysAgo))
}

private func makeWorkspace(
    _ id: String = "aaaaaaaaaaaaaaaa", client: ClientKind = .agent, lastUsedDaysAgo: Double? = 1,
    totalBytes: Int = 1_000, derivedDataBytes: Int? = nil, results: [ResultsFolderSnapshot] = [],
    isJobLockHeld: Bool = false, hasLiveSession: Bool = false
) -> WorkspaceSnapshot {
    WorkspaceSnapshot(
        id: id, client: client, lastUsedAt: lastUsedDaysAgo.map(daysAgo), totalBytes: totalBytes,
        derivedDataBytes: derivedDataBytes, results: results, isJobLockHeld: isJobLockHeld,
        hasLiveSession: hasLiveSession)
}

private func makeSnapshot(
    schedule: GarbageCollectionSchedule = .regular, freeBytes: Int = plentyOfFreeBytes,
    goneWorkspaceIDs: [String] = [], workspaces: [WorkspaceSnapshot] = [],
    packageFolders: [PackageFolderSnapshot] = [], isBuildLockHeld: Bool = false, records: [RecordSnapshot] = [],
    stages: [StageSnapshot] = [], sessionStages: [SessionStageSnapshot] = [],
    testFileFolders: [TestFileFolderSnapshot] = []
) -> GarbageCollectionSnapshot {
    GarbageCollectionSnapshot(
        now: now, schedule: schedule, freeBytes: freeBytes, goneWorkspaceIDs: goneWorkspaceIDs,
        workspaces: workspaces, packageFolders: packageFolders, isBuildLockHeld: isBuildLockHeld, records: records,
        stages: stages, sessionStages: sessionStages, testFileFolders: testFileFolders)
}

private func makeStage(
    _ id: String = "aaaaaaaaaaaaaaaa", bytes: Int = 700, lastUsedDaysAgo: Double? = 1, isJobLockHeld: Bool = false
) -> StageSnapshot {
    StageSnapshot(
        workspaceID: id, bytes: bytes, lastUsedAt: lastUsedDaysAgo.map(daysAgo) ?? .distantPast,
        isJobLockHeld: isJobLockHeld)
}

private func makeSessionStage(
    _ id: String = "20261214-093000-a1b2c3", bytes: Int = 900, isSessionLive: Bool = false
) -> SessionStageSnapshot {
    SessionStageSnapshot(sessionID: id, bytes: bytes, isSessionLive: isSessionLive)
}

private func plan(_ snapshot: GarbageCollectionSnapshot) -> GarbageCollectionPlan {
    GarbageCollectionPlanner.plan(snapshot)
}

private extension GarbageCollectionPlan {
    func paths(_ decision: GarbageCollectionDecision, rule: GarbageCollectionRule? = nil) -> [String] {
        actions.filter { $0.decision == decision && (rule == nil || $0.rule == rule) }.map(\.path)
    }
}

@Suite struct GoneWorkspaceRuleTests {
    @Test func deletesAWorkspaceTheClientReportedGone() {
        let result = plan(makeSnapshot(goneWorkspaceIDs: ["aaaaaaaaaaaaaaaa"], workspaces: [makeWorkspace()]))

        #expect(result.paths(.delete, rule: .goneWorkspace) == ["workspaces/aaaaaaaaaaaaaaaa"])
    }

    @Test func skipsAGoneIDThatIsNotAnExistingWorkspace() {
        let result = plan(makeSnapshot(goneWorkspaceIDs: ["bbbbbbbbbbbbbbbb"], workspaces: [makeWorkspace()]))

        #expect(result.paths(.delete).isEmpty)
        #expect(result.paths(.skip, rule: .goneWorkspace) == ["workspaces/bbbbbbbbbbbbbbbb"])
    }

    @Test func skipsAGoneIDWhoseWorkspaceBelongsToCi() {
        let result = plan(makeSnapshot(goneWorkspaceIDs: ["aaaaaaaaaaaaaaaa"], workspaces: [makeWorkspace(client: .ci)]))

        #expect(result.paths(.delete).isEmpty)
        #expect(result.actions.first?.reason.contains("ci") == true)
    }

    @Test func plansADuplicatedGoneIDOnce() {
        let result = plan(
            makeSnapshot(goneWorkspaceIDs: ["aaaaaaaaaaaaaaaa", "aaaaaaaaaaaaaaaa"], workspaces: [makeWorkspace()]))

        #expect(result.actions.count == 1)
    }
}

@Suite struct StaleWorkspaceRuleTests {
    @Test func deletesWorkspacesUnusedForMoreThanSevenDays() {
        let result = plan(
            makeSnapshot(workspaces: [
                makeWorkspace("aaaaaaaaaaaaaaaa", lastUsedDaysAgo: 7.5),
                makeWorkspace("bbbbbbbbbbbbbbbb", lastUsedDaysAgo: 6.5),
            ]))

        #expect(result.paths(.delete, rule: .staleWorkspace) == ["workspaces/aaaaaaaaaaaaaaaa"])
    }

    @Test func keepsAWorkspaceWithoutReadableMeta() {
        let result = plan(makeSnapshot(workspaces: [makeWorkspace(lastUsedDaysAgo: nil)]))

        #expect(result.actions.isEmpty)
    }

    @Test func skipsAStaleWorkspaceWhoseJobLockIsHeld() {
        let result = plan(makeSnapshot(workspaces: [makeWorkspace(lastUsedDaysAgo: 30, isJobLockHeld: true)]))

        #expect(result.paths(.delete).isEmpty)
        #expect(result.paths(.skip, rule: .staleWorkspace) == ["workspaces/aaaaaaaaaaaaaaaa"])
    }

    @Test func skipsAStaleWorkspaceWithALiveSession() {
        let result = plan(makeSnapshot(workspaces: [makeWorkspace(lastUsedDaysAgo: 30, hasLiveSession: true)]))

        #expect(result.paths(.delete).isEmpty)
        #expect(result.actions.first?.reason.contains("session") == true)
    }
}

@Suite struct OldResultsRuleTests {
    @Test func keepsTheNewestFiveResultsFolders() {
        let results = (1...7).map { makeResultsFolder($0) }
        let result = plan(makeSnapshot(workspaces: [makeWorkspace(results: results)]))

        #expect(
            result.paths(.delete, rule: .oldResults).sorted() == [
                "workspaces/aaaaaaaaaaaaaaaa/results/\(makeJobID(1))",
                "workspaces/aaaaaaaaaaaaaaaa/results/\(makeJobID(2))",
            ])
    }

    @Test func keepsEverythingWhenThereAreFiveOrFewerFolders() {
        let results = (1...5).map { makeResultsFolder($0) }

        #expect(plan(makeSnapshot(workspaces: [makeWorkspace(results: results)])).actions.isEmpty)
    }

    @Test func keepsFailuresYoungerThanFourteenDaysBeyondTheNewestFive() {
        var results = (3...8).map { makeResultsFolder($0) }
        results.append(makeResultsFolder(1, outcome: .testsFailed, finishedDaysAgo: 13))
        results.append(makeResultsFolder(2, outcome: .buildFailed, finishedDaysAgo: 15))
        let result = plan(makeSnapshot(workspaces: [makeWorkspace(results: results)]))

        let deleted = result.paths(.delete, rule: .oldResults)

        #expect(deleted.contains { $0.hasSuffix(makeJobID(2)) })
        #expect(!deleted.contains { $0.hasSuffix(makeJobID(1)) })
        #expect(deleted.contains { $0.hasSuffix(makeJobID(3)) })
    }

    @Test func deletesOldFoldersWhoseOutcomeIsUnknown() {
        let results = (2...7).map { makeResultsFolder($0) } + [makeResultsFolder(1, outcome: nil)]

        let result = plan(makeSnapshot(workspaces: [makeWorkspace(results: results)]))

        #expect(result.paths(.delete, rule: .oldResults).count == 2)
    }

    @Test func skipsResultsOfAWorkspaceWhoseJobLockIsHeld() {
        let results = (1...6).map { makeResultsFolder($0) }
        let result = plan(makeSnapshot(workspaces: [makeWorkspace(results: results, isJobLockHeld: true)]))

        #expect(result.paths(.delete).isEmpty)
        #expect(result.paths(.skip, rule: .oldResults).count == 1)
    }

    @Test func plansNothingInsideAWorkspaceThatIsDeleted() {
        let results = (1...8).map { makeResultsFolder($0) }
        let result = plan(makeSnapshot(workspaces: [makeWorkspace(lastUsedDaysAgo: 30, results: results)]))

        #expect(result.paths(.delete) == ["workspaces/aaaaaaaaaaaaaaaa"])
    }
}

@Suite struct DerivedDataRuleTests {
    @Test func nightlyWipesDerivedDataOfCiWorkspacesOnly() {
        let result = plan(
            makeSnapshot(
                schedule: .nightly,
                workspaces: [
                    makeWorkspace("aaaaaaaaaaaaaaaa", client: .agent, derivedDataBytes: 50),
                    makeWorkspace("bbbbbbbbbbbbbbbb", client: .ci, derivedDataBytes: 70),
                ]))

        #expect(result.paths(.delete) == ["workspaces/bbbbbbbbbbbbbbbb/DerivedData"])
        #expect(result.actions.first?.rule == .ciDerivedData)
    }

    @Test func regularRunLeavesCiDerivedDataAlone() {
        let result = plan(makeSnapshot(workspaces: [makeWorkspace(client: .ci, derivedDataBytes: 70)]))

        #expect(result.actions.isEmpty)
    }

    @Test func lowDiskWipesLeastRecentlyUsedFirstAndStopsOnceTheEstimateReachesTheMinimum() {
        let result = plan(
            makeSnapshot(
                freeBytes: 140 * gigabyte,
                workspaces: [
                    makeWorkspace("aaaaaaaaaaaaaaaa", lastUsedDaysAgo: 1, derivedDataBytes: 6 * gigabyte),
                    makeWorkspace("bbbbbbbbbbbbbbbb", lastUsedDaysAgo: 5, derivedDataBytes: 6 * gigabyte),
                    makeWorkspace("cccccccccccccccc", lastUsedDaysAgo: 3, derivedDataBytes: 6 * gigabyte),
                ]))

        #expect(
            result.paths(.delete, rule: .lowDiskDerivedData) == [
                "workspaces/bbbbbbbbbbbbbbbb/DerivedData", "workspaces/cccccccccccccccc/DerivedData",
            ])
        #expect(result.estimatedFreeBytesAfter == 152 * gigabyte)
    }

    @Test func lowDiskDoesNothingWhenFreeSpaceIsAtTheMinimum() {
        let result = plan(
            makeSnapshot(freeBytes: 150 * gigabyte, workspaces: [makeWorkspace(derivedDataBytes: 6 * gigabyte)]))

        #expect(result.actions.isEmpty)
    }

    @Test func lowDiskCountsWhatTheNightlyWipeFreedAndDoesNotWipeTwice() {
        let result = plan(
            makeSnapshot(
                schedule: .nightly, freeBytes: 145 * gigabyte,
                workspaces: [
                    makeWorkspace("aaaaaaaaaaaaaaaa", client: .ci, lastUsedDaysAgo: 5, derivedDataBytes: 6 * gigabyte),
                    makeWorkspace("bbbbbbbbbbbbbbbb", lastUsedDaysAgo: 1, derivedDataBytes: 6 * gigabyte),
                ]))

        #expect(result.paths(.delete) == ["workspaces/aaaaaaaaaaaaaaaa/DerivedData"])
    }

    @Test func lowDiskSkipsAWorkspaceWithALiveSessionAndMovesOn() {
        let result = plan(
            makeSnapshot(
                freeBytes: 140 * gigabyte,
                workspaces: [
                    makeWorkspace("aaaaaaaaaaaaaaaa", lastUsedDaysAgo: 5, derivedDataBytes: 20 * gigabyte, hasLiveSession: true),
                    makeWorkspace("bbbbbbbbbbbbbbbb", lastUsedDaysAgo: 1, derivedDataBytes: 20 * gigabyte),
                ]))

        #expect(result.paths(.skip, rule: .lowDiskDerivedData) == ["workspaces/aaaaaaaaaaaaaaaa/DerivedData"])
        #expect(result.paths(.delete, rule: .lowDiskDerivedData) == ["workspaces/bbbbbbbbbbbbbbbb/DerivedData"])
    }

    @Test func skipsDerivedDataWhenTheWorkspaceJobLockIsHeld() {
        let result = plan(
            makeSnapshot(
                schedule: .nightly,
                workspaces: [makeWorkspace(client: .ci, derivedDataBytes: 70, isJobLockHeld: true)]))

        #expect(result.paths(.delete).isEmpty)
        #expect(result.paths(.skip, rule: .ciDerivedData) == ["workspaces/aaaaaaaaaaaaaaaa/DerivedData"])
    }
}

@Suite struct PackagesWipeRuleTests {
    private let packageFolders = [
        PackageFolderSnapshot(path: "packages/xcode", bytes: 300),
        PackageFolderSnapshot(path: "packages/swiftpm", bytes: 200),
    ]

    @Test func weeklyDeletesBothPackageFolderContents() {
        let result = plan(makeSnapshot(schedule: .weekly, packageFolders: packageFolders))

        #expect(result.paths(.delete, rule: .packagesWipe) == ["packages/xcode", "packages/swiftpm"])
        #expect(result.estimatedFreeBytesAfter == plentyOfFreeBytes + 500)
    }

    @Test func weeklySkipsThePackagesWhenTheBuildLockIsHeld() {
        let result = plan(makeSnapshot(schedule: .weekly, packageFolders: packageFolders, isBuildLockHeld: true))

        #expect(result.paths(.delete).isEmpty)
        #expect(result.paths(.skip, rule: .packagesWipe) == ["packages/xcode", "packages/swiftpm"])
    }

    @Test func nightlyLeavesThePackagesAlone() {
        let result = plan(makeSnapshot(schedule: .nightly, packageFolders: packageFolders))

        #expect(result.actions.isEmpty)
    }
}

@Suite struct OldRecordsRuleTests {
    @Test func deletesRecordsThatEndedMoreThanFourteenDaysAgo() {
        let result = plan(
            makeSnapshot(records: [
                RecordSnapshot(path: "jobs/old", bytes: 10, endedAt: daysAgo(15)),
                RecordSnapshot(path: "sessions/old", bytes: 10, endedAt: daysAgo(14.5)),
                RecordSnapshot(path: "jobs/recent", bytes: 10, endedAt: daysAgo(13)),
                RecordSnapshot(path: "jobs/running", bytes: 10, endedAt: nil),
            ]))

        #expect(result.paths(.delete, rule: .oldRecords) == ["jobs/old", "sessions/old"])
    }
}

@Suite struct GarbageCollectionPlanTests {
    @Test func estimatesFreeSpaceAsFreeBytesPlusEverythingDeleted() {
        let result = plan(
            makeSnapshot(
                freeBytes: 400 * gigabyte,
                workspaces: [makeWorkspace(lastUsedDaysAgo: 30, totalBytes: 700)],
                records: [RecordSnapshot(path: "jobs/old", bytes: 30, endedAt: daysAgo(20))]))

        #expect(result.estimatedFreeBytesAfter == 400 * gigabyte + 730)
    }

    @Test func doesNotCountSkippedActionsAsFreed() {
        let result = plan(
            makeSnapshot(workspaces: [makeWorkspace(lastUsedDaysAgo: 30, totalBytes: 700, isJobLockHeld: true)]))

        #expect(result.estimatedFreeBytesAfter == plentyOfFreeBytes)
    }

    @Test func neverPlansAnythingInsideTheCiFolderOrTheTrash() {
        let results = (1...8).map { makeResultsFolder($0) }
        let result = plan(
            makeSnapshot(
                schedule: .nightly, freeBytes: 0, goneWorkspaceIDs: ["aaaaaaaaaaaaaaaa"],
                workspaces: [
                    makeWorkspace("aaaaaaaaaaaaaaaa", lastUsedDaysAgo: 30, results: results),
                    makeWorkspace("bbbbbbbbbbbbbbbb", client: .ci, derivedDataBytes: 5),
                ],
                records: [RecordSnapshot(path: "jobs/old", bytes: 10, endedAt: daysAgo(20))]))

        for action in result.actions {
            #expect(!action.path.hasPrefix("ci"))
            #expect(!action.path.hasPrefix(".trash"))
        }
    }

    @Test func encodesTheActionDecisionUnderTheActionKey() throws {
        let action = PlannedAction(
            rule: .oldRecords, path: "jobs/x", bytes: 5, decision: .delete, reason: "ended 20 days ago")

        let json = try JSONSerialization.jsonObject(with: ContractJSON.makeEncoder().encode(action))
        let object = try #require(json as? [String: Any])

        #expect(Set(object.keys) == ["rule", "root", "path", "bytes", "action", "reason"])
        #expect(object["rule"] as? String == "old-records")
        #expect(object["action"] as? String == "delete")
    }
}

@Suite struct StageRuleTests {
    @Test func deletesTheStageOfAWorkspaceDeletedInThisPlan() {
        let result = plan(
            makeSnapshot(
                workspaces: [makeWorkspace(lastUsedDaysAgo: 30)], stages: [makeStage(lastUsedDaysAgo: 0)]))

        #expect(result.paths(.delete, rule: .stageOfRemovedWorkspace) == ["aaaaaaaaaaaaaaaa"])
        #expect(result.actions.last?.root == .stage)
    }

    @Test func deletesTheStageOfAWorkspaceWhoseFolderIsGone() {
        let result = plan(makeSnapshot(stages: [makeStage("bbbbbbbbbbbbbbbb", lastUsedDaysAgo: 0)]))

        #expect(result.paths(.delete, rule: .stageOfRemovedWorkspace) == ["bbbbbbbbbbbbbbbb"])
        #expect(result.actions.first?.reason == "its workspace folder no longer exists")
    }

    @Test func deletesAStageUnusedForMoreThanSevenDays() {
        let result = plan(
            makeSnapshot(
                workspaces: [makeWorkspace()],
                stages: [makeStage(lastUsedDaysAgo: 8), makeStage("bbbbbbbbbbbbbbbb", lastUsedDaysAgo: 6)]))
        let staleOnly = makeSnapshot(workspaces: [makeWorkspace(), makeWorkspace("bbbbbbbbbbbbbbbb")], stages: [makeStage("bbbbbbbbbbbbbbbb", lastUsedDaysAgo: 6)])

        #expect(result.paths(.delete, rule: .staleStage) == ["aaaaaaaaaaaaaaaa"])
        #expect(plan(staleOnly).actions.isEmpty)
    }

    @Test func treatsAStageWithoutALastUsedMarkerAsStale() {
        let result = plan(makeSnapshot(workspaces: [makeWorkspace()], stages: [makeStage(lastUsedDaysAgo: nil)]))

        #expect(result.paths(.delete, rule: .staleStage) == ["aaaaaaaaaaaaaaaa"])
    }

    @Test func plansAStageOnceWhenBothRulesApply() {
        let result = plan(makeSnapshot(stages: [makeStage(lastUsedDaysAgo: 30)]))

        #expect(result.actions.map(\.rule) == [.stageOfRemovedWorkspace])
    }

    @Test func skipsAStageWhoseWorkspaceLockIsHeld() {
        let result = plan(
            makeSnapshot(workspaces: [makeWorkspace()], stages: [makeStage(lastUsedDaysAgo: 30, isJobLockHeld: true)]))

        #expect(result.paths(.delete).isEmpty)
        #expect(result.paths(.skip, rule: .staleStage) == ["aaaaaaaaaaaaaaaa"])
        #expect(result.actions.first?.reason == "a job holds the workspace lock")
    }

    @Test func doesNotCountStageBytesAsFreedSpaceOnTheBuildVolume() {
        let result = plan(
            makeSnapshot(freeBytes: 1_000, stages: [makeStage(bytes: 5_000, lastUsedDaysAgo: 30)]))

        #expect(result.paths(.delete).count == 1)
        #expect(result.estimatedFreeBytesAfter == 1_000)
    }

    @Test func encodesTheRootOfEveryAction() throws {
        let stageAction = PlannedAction(
            rule: .staleStage, root: .stage, path: "aaaaaaaaaaaaaaaa", bytes: 5, decision: .delete, reason: "unused")
        let recordAction = PlannedAction(rule: .oldRecords, path: "jobs/x", bytes: 5, decision: .delete, reason: "old")

        let stageJSON = try #require(
            JSONSerialization.jsonObject(with: ContractJSON.makeEncoder().encode(stageAction)) as? [String: Any])
        let recordJSON = try #require(
            JSONSerialization.jsonObject(with: ContractJSON.makeEncoder().encode(recordAction)) as? [String: Any])

        #expect(Set(stageJSON.keys) == ["rule", "root", "path", "bytes", "action", "reason"])
        #expect(stageJSON["root"] as? String == "stage")
        #expect(recordJSON["root"] as? String == "mac-test")
    }
}

@Suite struct SessionStageRuleTests {
    @Test func deletesTheFolderOfAnEndedSessionInTheStageRoot() {
        let result = plan(makeSnapshot(sessionStages: [makeSessionStage()]))

        let action = result.actions.first
        #expect(action?.rule == .sessionStageOfEndedSession)
        #expect(action?.root == .stage)
        #expect(action?.path == "sessions/20261214-093000-a1b2c3")
        #expect(action?.displayPath == "stage/sessions/20261214-093000-a1b2c3")
        #expect(action?.decision == .delete)
        #expect(action?.bytes == 900)
    }

    @Test func keepsTheFolderOfALiveSession() {
        let result = plan(makeSnapshot(sessionStages: [makeSessionStage(isSessionLive: true)]))

        #expect(result.actions.isEmpty)
    }

    @Test func doesNotCountFolderBytesAsFreeSpaceOnTheBuildVolume() {
        let result = plan(makeSnapshot(freeBytes: plentyOfFreeBytes, sessionStages: [makeSessionStage(bytes: 5_000)]))

        #expect(result.estimatedFreeBytesAfter == plentyOfFreeBytes)
    }
}

@Suite struct OldTestFilesRuleTests {
    private let folder = TestFileFolderSnapshot(
        path: "Library/Containers/dev.macnode.fixture/Data/tmp", oldEntryCount: 1, oldEntryBytes: 500, problem: nil)

    @Test(arguments: [GarbageCollectionSchedule.regular, .weekly])
    func runsOnlyNightly(schedule: GarbageCollectionSchedule) {
        let result = plan(makeSnapshot(schedule: schedule, testFileFolders: [folder]))

        #expect(result.actions.isEmpty)
    }

    @Test func theirBytesDoNotCountAsFreedOnTheBuildVolume() {
        let result = plan(makeSnapshot(schedule: .nightly, testFileFolders: [folder]))

        #expect(result.paths(.delete, rule: .oldTestFiles) == [folder.path])
        #expect(result.estimatedFreeBytesAfter == plentyOfFreeBytes)
    }
}
