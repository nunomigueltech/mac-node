import Foundation

public enum GarbageCollectionSchedule: String, Codable, Sendable {
    case regular
    case nightly
    case weekly
}

public enum GarbageCollectionRule: String, Codable, Sendable, CaseIterable {
    case goneWorkspace = "gone-workspace"
    case staleWorkspace = "stale-workspace"
    case oldResults = "old-results"
    case ciDerivedData = "ci-derived-data"
    case packagesWipe = "packages-wipe"
    case lowDiskDerivedData = "low-disk-derived-data"
    case oldRecords = "old-records"
    case stageOfRemovedWorkspace = "stage-of-removed-workspace"
    case staleStage = "stale-stage"
    case sessionStageOfEndedSession = "session-stage-of-ended-session"
    case oldTestFiles = "old-test-files"
}

/// The folder an action's path is relative to.
public enum GarbageCollectionRoot: String, Codable, Sendable {
    case macTest = "mac-test"
    /// The per-workspace test stages and the per-session folders (under `sessions/`) on the internal disk.
    case stage
    /// builder's home folder.
    case home
}

public enum GarbageCollectionDecision: String, Codable, Sendable {
    case delete
    case skip
}

/// One thing gc does or declines to do. `path` is relative to `root`. For `packages-wipe` it names
/// the package folder whose contents are deleted, never the folder itself.
public struct PlannedAction: Encodable, Sendable, Equatable {
    public let rule: GarbageCollectionRule
    public let root: GarbageCollectionRoot
    public let path: String
    public let bytes: Int
    public let decision: GarbageCollectionDecision
    public let reason: String

    init(
        rule: GarbageCollectionRule, root: GarbageCollectionRoot = .macTest, path: String, bytes: Int,
        decision: GarbageCollectionDecision, reason: String
    ) {
        self.rule = rule
        self.root = root
        self.path = path
        self.bytes = bytes
        self.decision = decision
        self.reason = reason
    }

    /// The path as logs name it: stage paths start with `stage/`, home paths with `home/`.
    var displayPath: String {
        root == .macTest ? path : "\(root.rawValue)/\(path)"
    }

    func skipped(because reason: String) -> PlannedAction {
        PlannedAction(rule: rule, root: root, path: path, bytes: bytes, decision: .skip, reason: reason)
    }

    private enum CodingKeys: String, CodingKey {
        case rule
        case root
        case path
        case bytes
        case decision = "action"
        case reason
    }
}

enum GarbageCollectionPolicy {
    private static let secondsPerDay: TimeInterval = 86_400

    static let staleWorkspaceAgeSeconds = 7 * secondsPerDay
    static let keptResultsFolderCount = 5
    static let keptFailureAgeSeconds = 14 * secondsPerDay
    static let minimumFreeBytes = 150 * 1_000_000_000
    static let endedRecordAgeSeconds = 14 * secondsPerDay
    static let testFileAgeSeconds = secondsPerDay

    static func wholeDays(_ seconds: TimeInterval) -> Int {
        Int(seconds / secondsPerDay)
    }
}

struct ResultsFolderSnapshot: Equatable {
    let jobID: String
    let bytes: Int
    /// From the job's result.json; nil when the job record is gone or has no result.
    let outcome: JobOutcome?
    let finishedAt: Date?
}

struct WorkspaceSnapshot: Equatable {
    let id: String
    let client: ClientKind
    /// Nil when meta.json is missing or unreadable, e.g. while the workspace is being created.
    let lastUsedAt: Date?
    let totalBytes: Int
    /// Nil when the workspace has no DerivedData folder.
    let derivedDataBytes: Int?
    let results: [ResultsFolderSnapshot]
    let isJobLockHeld: Bool
    let hasLiveSession: Bool
}

/// A workspace's stage on the internal disk.
struct StageSnapshot: Equatable {
    let workspaceID: String
    let bytes: Int
    /// `.distantPast` for a stage without a `.last-used` file, so it counts as the oldest.
    let lastUsedAt: Date
    let isJobLockHeld: Bool
}

/// A session's folder on the internal disk.
struct SessionStageSnapshot: Equatable {
    let sessionID: String
    let bytes: Int
    /// The session is not ended, or its keeper still runs.
    let isSessionLive: Bool
}

struct PackageFolderSnapshot: Equatable {
    let path: String
    let bytes: Int
}

/// A job or session record folder.
struct RecordSnapshot: Equatable {
    let path: String
    let bytes: Int
    /// Nil unless the record is terminal and its runner or keeper is gone.
    let endedAt: Date?
}

struct GarbageCollectionSnapshot {
    let now: Date
    let schedule: GarbageCollectionSchedule
    let freeBytes: Int
    let goneWorkspaceIDs: [String]
    let workspaces: [WorkspaceSnapshot]
    /// Only taken for the weekly schedule.
    let packageFolders: [PackageFolderSnapshot]
    let isBuildLockHeld: Bool
    let records: [RecordSnapshot]
    let stages: [StageSnapshot]
    let sessionStages: [SessionStageSnapshot]
    /// Only taken for the nightly schedule.
    let testFileFolders: [TestFileFolderSnapshot]
}

struct GarbageCollectionPlan: Equatable {
    let actions: [PlannedAction]
    let estimatedFreeBytesAfter: Int
}

/// The rules of gc as a pure function of what is on disk. Rules run in this order: gone workspaces, stale
/// workspaces, old results, the nightly wipe of ci DerivedData, the weekly package wipe, the low-disk wipe of
/// DerivedData, old records, the nightly old test files, stages of removed workspaces, stale stages, session folders of
/// ended sessions. The low-disk rule comes after the wipes so it counts what they free. Old test files are found
/// through the test stages, so they come before the stage rules.
struct GarbageCollectionPlanner {
    static func plan(_ snapshot: GarbageCollectionSnapshot) -> GarbageCollectionPlan {
        var planner = GarbageCollectionPlanner(snapshot: snapshot)
        planner.planGoneWorkspaces()
        planner.planStaleWorkspaces()
        planner.planOldResults()
        if snapshot.schedule == .nightly { planner.planCiDerivedDataWipe() }
        if snapshot.schedule == .weekly { planner.planPackagesWipe() }
        planner.planLowDiskDerivedDataWipe()
        planner.planOldRecords()
        if snapshot.schedule == .nightly { planner.planOldTestFiles() }
        planner.planStagesOfRemovedWorkspaces()
        planner.planStaleStages()
        planner.planSessionStagesOfEndedSessions()
        return GarbageCollectionPlan(actions: planner.actions, estimatedFreeBytesAfter: planner.estimatedFreeBytes)
    }

    private let snapshot: GarbageCollectionSnapshot
    private var actions: [PlannedAction] = []
    private var estimatedFreeBytes: Int
    private var removedWorkspaceIDs: Set<String> = []
    private var wipedDerivedDataIDs: Set<String> = []
    private var plannedStageIDs: Set<String> = []

    private init(snapshot: GarbageCollectionSnapshot) {
        self.snapshot = snapshot
        estimatedFreeBytes = snapshot.freeBytes
    }

    private var remainingWorkspaces: [WorkspaceSnapshot] {
        snapshot.workspaces.filter { !removedWorkspaceIDs.contains($0.id) }
    }

    // MARK: Rules

    private mutating func planGoneWorkspaces() {
        var seenIDs: Set<String> = []
        for id in snapshot.goneWorkspaceIDs where seenIDs.insert(id).inserted {
            let path = Self.workspacePath(id)
            guard let workspace = snapshot.workspaces.first(where: { $0.id == id }) else {
                skip(.goneWorkspace, path, bytes: 0, "it is not an existing workspace folder")
                continue
            }
            guard workspace.client != .ci else {
                skip(.goneWorkspace, path, bytes: workspace.totalBytes, "it belongs to the ci client")
                continue
            }
            removeWorkspace(workspace, rule: .goneWorkspace, reason: "the client reported its source as gone")
        }
    }

    private mutating func planStaleWorkspaces() {
        for workspace in remainingWorkspaces {
            guard let lastUsedAt = workspace.lastUsedAt else { continue }
            let unusedSeconds = snapshot.now.timeIntervalSince(lastUsedAt)
            guard unusedSeconds > GarbageCollectionPolicy.staleWorkspaceAgeSeconds else { continue }
            let unusedDays = GarbageCollectionPolicy.wholeDays(unusedSeconds)
            removeWorkspace(workspace, rule: .staleWorkspace, reason: "unused for \(unusedDays) days")
        }
    }

    private mutating func planOldResults() {
        for workspace in remainingWorkspaces {
            let newestFirst = workspace.results.sorted { $0.jobID > $1.jobID }
            let olderFolders = newestFirst.dropFirst(GarbageCollectionPolicy.keptResultsFolderCount)
            for folder in olderFolders where !isRecentFailure(folder) {
                let path = "\(Self.workspacePath(workspace.id))/results/\(folder.jobID)"
                let reason = "not among the newest \(GarbageCollectionPolicy.keptResultsFolderCount) results"
                removeInsideWorkspace(workspace, rule: .oldResults, path: path, bytes: folder.bytes, reason: reason)
            }
        }
    }

    private mutating func planCiDerivedDataWipe() {
        for workspace in remainingWorkspaces where workspace.client == .ci {
            wipeDerivedData(of: workspace, rule: .ciDerivedData, reason: "nightly wipe of a ci workspace")
        }
    }

    private mutating func planPackagesWipe() {
        for folder in snapshot.packageFolders {
            if snapshot.isBuildLockHeld {
                skip(.packagesWipe, folder.path, bytes: folder.bytes, "the build lock is held")
            } else {
                delete(.packagesWipe, folder.path, bytes: folder.bytes, "weekly wipe of the package cache contents")
            }
        }
    }

    private mutating func planLowDiskDerivedDataWipe() {
        let leastRecentlyUsedFirst = remainingWorkspaces.sorted {
            ($0.lastUsedAt ?? .distantFuture) < ($1.lastUsedAt ?? .distantFuture)
        }
        for workspace in leastRecentlyUsedFirst {
            guard estimatedFreeBytes < GarbageCollectionPolicy.minimumFreeBytes else { return }
            guard !wipedDerivedDataIDs.contains(workspace.id) else { continue }
            wipeDerivedData(of: workspace, rule: .lowDiskDerivedData, reason: "free space is below the minimum")
        }
    }

    private mutating func planOldRecords() {
        for record in snapshot.records {
            guard let endedAt = record.endedAt else { continue }
            let endedSeconds = snapshot.now.timeIntervalSince(endedAt)
            guard endedSeconds > GarbageCollectionPolicy.endedRecordAgeSeconds else { continue }
            let endedDays = GarbageCollectionPolicy.wholeDays(endedSeconds)
            delete(.oldRecords, record.path, bytes: record.bytes, "ended \(endedDays) days ago")
        }
    }

    private mutating func planOldTestFiles() {
        for folder in snapshot.testFileFolders {
            if let problem = folder.problem {
                skip(.oldTestFiles, folder.path, root: .home, bytes: 0, problem)
            } else {
                let ageHours = Int(GarbageCollectionPolicy.testFileAgeSeconds / 3600)
                delete(
                    .oldTestFiles, folder.path, root: .home, bytes: folder.oldEntryBytes,
                    "\(folder.oldEntryCount) entries older than \(ageHours) hours")
            }
        }
    }

    private mutating func planStagesOfRemovedWorkspaces() {
        let existingWorkspaceIDs = Set(snapshot.workspaces.map(\.id))
        for stage in snapshot.stages {
            let isWorkspaceRemoved = removedWorkspaceIDs.contains(stage.workspaceID)
            guard isWorkspaceRemoved || !existingWorkspaceIDs.contains(stage.workspaceID) else { continue }
            let reason = isWorkspaceRemoved ? "its workspace is deleted" : "its workspace folder no longer exists"
            removeStage(stage, rule: .stageOfRemovedWorkspace, reason: reason)
        }
    }

    private mutating func planStaleStages() {
        for stage in snapshot.stages where !plannedStageIDs.contains(stage.workspaceID) {
            let unusedSeconds = snapshot.now.timeIntervalSince(stage.lastUsedAt)
            guard unusedSeconds > GarbageCollectionPolicy.staleWorkspaceAgeSeconds else { continue }
            let hasLastUsedMarker = stage.lastUsedAt != .distantPast
            let reason =
                hasLastUsedMarker
                ? "unused for \(GarbageCollectionPolicy.wholeDays(unusedSeconds)) days" : "it has no last-used marker"
            removeStage(stage, rule: .staleStage, reason: reason)
        }
    }

    private mutating func planSessionStagesOfEndedSessions() {
        for sessionStage in snapshot.sessionStages where !sessionStage.isSessionLive {
            let path = MacTestPaths.sessionStageRelativePath(id: sessionStage.sessionID)
            delete(
                .sessionStageOfEndedSession, path, root: .stage, bytes: sessionStage.bytes,
                "its session is ended or gone")
        }
    }

    // MARK: Workspace actions

    private func isRecentFailure(_ folder: ResultsFolderSnapshot) -> Bool {
        guard let outcome = folder.outcome, outcome != .passed, let finishedAt = folder.finishedAt else {
            return false
        }
        return snapshot.now.timeIntervalSince(finishedAt) < GarbageCollectionPolicy.keptFailureAgeSeconds
    }

    private func reasonToLeaveAlone(_ workspace: WorkspaceSnapshot) -> String? {
        if workspace.hasLiveSession { return "a UI session uses the workspace" }
        if workspace.isJobLockHeld { return "a job holds the workspace lock" }
        return nil
    }

    private mutating func removeWorkspace(_ workspace: WorkspaceSnapshot, rule: GarbageCollectionRule, reason: String) {
        let path = Self.workspacePath(workspace.id)
        if let leaveAloneReason = reasonToLeaveAlone(workspace) {
            skip(rule, path, bytes: workspace.totalBytes, leaveAloneReason)
            return
        }
        delete(rule, path, bytes: workspace.totalBytes, reason)
        removedWorkspaceIDs.insert(workspace.id)
    }

    private mutating func removeStage(_ stage: StageSnapshot, rule: GarbageCollectionRule, reason: String) {
        plannedStageIDs.insert(stage.workspaceID)
        if stage.isJobLockHeld {
            skip(rule, stage.workspaceID, root: .stage, bytes: stage.bytes, "a job holds the workspace lock")
        } else {
            delete(rule, stage.workspaceID, root: .stage, bytes: stage.bytes, reason)
        }
    }

    private mutating func removeInsideWorkspace(
        _ workspace: WorkspaceSnapshot, rule: GarbageCollectionRule, path: String, bytes: Int, reason: String
    ) {
        if let leaveAloneReason = reasonToLeaveAlone(workspace) {
            skip(rule, path, bytes: bytes, leaveAloneReason)
        } else {
            delete(rule, path, bytes: bytes, reason)
        }
    }

    private mutating func wipeDerivedData(of workspace: WorkspaceSnapshot, rule: GarbageCollectionRule, reason: String) {
        guard let bytes = workspace.derivedDataBytes else { return }
        let path = "\(Self.workspacePath(workspace.id))/DerivedData"
        removeInsideWorkspace(workspace, rule: rule, path: path, bytes: bytes, reason: reason)
        wipedDerivedDataIDs.insert(workspace.id)
    }

    // MARK: Recording

    /// Stage and home bytes are on the internal disk, so they do not count toward the estimate of free space on the
    /// build volume.
    private mutating func delete(
        _ rule: GarbageCollectionRule, _ path: String, root: GarbageCollectionRoot = .macTest, bytes: Int, _ reason: String
    ) {
        actions.append(PlannedAction(rule: rule, root: root, path: path, bytes: bytes, decision: .delete, reason: reason))
        if root == .macTest { estimatedFreeBytes += bytes }
    }

    private mutating func skip(
        _ rule: GarbageCollectionRule, _ path: String, root: GarbageCollectionRoot = .macTest, bytes: Int, _ reason: String
    ) {
        actions.append(PlannedAction(rule: rule, root: root, path: path, bytes: bytes, decision: .skip, reason: reason))
    }

    private static func workspacePath(_ id: String) -> String {
        "workspaces/\(id)"
    }
}
