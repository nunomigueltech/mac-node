import Foundation

public enum GarbageCollectionError: Error, CustomStringConvertible {
    case alreadyRunning

    public var description: String {
        switch self {
        case .alreadyRunning: "Another gc is running (it holds locks/gc.lock)"
        }
    }
}

/// A folder under the builder's home that gc measures but never deletes from.
public struct DirectoryReport: Encodable, Sendable, Equatable {
    public let name: String
    /// Absolute.
    public let path: String
    public let bytes: Int
    /// Direct entries.
    public let count: Int
}

/// The output of `mac-run gc`. Actions are what was done: in a real run an action that could not be carried
/// out is reported as a skip with the reason.
public struct GarbageCollectionReport: Encodable, Sendable, Equatable {
    public let isDryRun: Bool
    public let schedule: GarbageCollectionSchedule
    public let freeBytesBefore: Int
    /// An estimate in a dry run, measured after the deletions otherwise.
    public let freeBytesAfter: Int
    public let actions: [PlannedAction]
    public let reports: [DirectoryReport]

    private enum CodingKeys: String, CodingKey {
        case isDryRun = "dry_run"
        case schedule
        case freeBytesBefore = "free_bytes_before"
        case freeBytesAfter = "free_bytes_after"
        case actions
        case reports
    }
}

/// Reads what is on disk, plans with `GarbageCollectionPlanner`, and carries the plan out through
/// `ConfinedDeletion`. A dry run reads, and appends to gc.log the summary line and one line for each
/// file that macOS refused to open; it changes nothing else.
public struct GarbageCollector: Sendable {
    private static let libraryReports: [(name: String, relativePath: String)] = [
        ("diagnostic-reports", "Library/Logs/DiagnosticReports"),
        ("xctest-devices", "Library/Developer/XCTestDevices"),
        ("xcode-derived-data", "Library/Developer/Xcode/DerivedData"),
        ("coresimulator-caches", "Library/Developer/CoreSimulator/Caches"),
    ]
    private static let packageFolderPaths = ["packages/xcode", "packages/swiftpm"]

    private let paths: MacTestPaths
    private let homeDirectory: URL
    private let readFreeBytes: @Sendable (URL) throws -> Int
    private let now: @Sendable () -> Date

    /// Called with each deletion just before it is carried out, while its locks are held.
    var beforeDeletion: @Sendable (PlannedAction) -> Void = { _ in }

    public init(
        paths: MacTestPaths,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        readFreeBytes: @escaping @Sendable (URL) throws -> Int = GarbageCollector.readFreeDiskBytes(of:),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.paths = paths
        self.homeDirectory = homeDirectory
        self.readFreeBytes = readFreeBytes
        self.now = now
    }

    /// The space the volume of `directory` can give to important work, as Finder shows it.
    ///
    /// macOS answers the important-usage key with 0, not an error, to a process without a GUI login
    /// session, such as the admin user over SSH. Then the plain free space (what `df` shows) is used.
    public static func readFreeDiskBytes(of directory: URL) throws -> Int {
        let values = try directory.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
        ])
        let importantUsageBytes = values.volumeAvailableCapacityForImportantUsage.map { Int($0) }
        let freeBytes = Self.chooseFreeDiskBytes(
            importantUsageBytes: importantUsageBytes, plainBytes: values.volumeAvailableCapacity)
        guard let freeBytes else {
            throw CommandLineError.internalFailure("Cannot read the free disk space of \(directory.path)")
        }
        return freeBytes
    }

    /// The important-usage reading when it is positive, else the plain one; nil when neither can be read.
    static func chooseFreeDiskBytes(importantUsageBytes: Int?, plainBytes: Int?) -> Int? {
        if let importantUsageBytes, importantUsageBytes > 0 { return importantUsageBytes }
        return plainBytes ?? importantUsageBytes
    }

    /// The part of a `gc.log` summary line that doctor looks for, for example `schedule=nightly dry_run=false`.
    static func summaryMarker(schedule: GarbageCollectionSchedule, isDryRun: Bool) -> String {
        "schedule=\(schedule.rawValue) dry_run=\(isDryRun)"
    }

    /// Throws `GarbageCollectionError.alreadyRunning` when another gc holds `locks/gc.lock`.
    public func run(
        schedule: GarbageCollectionSchedule, isDryRun: Bool, goneWorkspaces: [WorkspaceID]
    ) throws -> GarbageCollectionReport {
        let gcLock = NamedLock(name: "gc", fileURL: paths.gcLockFile)
        guard let heldGCLock = try LockAcquisition.tryAcquire(gcLock, holder: nil) else {
            throw GarbageCollectionError.alreadyRunning
        }
        defer { heldGCLock.release() }

        let deletion = try ConfinedDeletion.macTestRoot(paths.root)
        let hasStageRoot = FileManager.default.fileExists(atPath: paths.stageRoot.path(percentEncoded: false))
        let stageDeletion = hasStageRoot ? try ConfinedDeletion(root: paths.stageRoot) : nil
        if !isDryRun {
            try deletion.emptyTrash()
            try stageDeletion?.emptyTrash()
        }

        let freeBytesBefore = try readFreeBytes(paths.root)
        let records = RecordReader()
        let snapshot = try readSnapshot(
            schedule: schedule, freeBytes: freeBytesBefore, goneWorkspaceIDs: goneWorkspaces.map(\.rawValue),
            deletion: deletion, stageDeletion: stageDeletion, records: records)
        for refusal in records.refusals.sorted() {
            try LogFile.appendLine("\(timestamp()) unknown, kept this time: \(refusal)", to: paths.gcLogFile)
        }
        let plan = GarbageCollectionPlanner.plan(snapshot)
        let reports = try schedule == .weekly ? readLibraryReports() : []

        let actions: [PlannedAction]
        let freeBytesAfter: Int
        if isDryRun {
            actions = plan.actions
            freeBytesAfter = plan.estimatedFreeBytesAfter
        } else {
            actions = try carryOut(plan.actions, macTestDeletion: deletion, stageDeletion: stageDeletion)
            try deletion.emptyTrash()
            try stageDeletion?.emptyTrash()
            freeBytesAfter = try readFreeBytes(paths.root)
        }

        try appendSummaryLine(schedule: schedule, isDryRun: isDryRun, actions: actions)
        return GarbageCollectionReport(
            isDryRun: isDryRun, schedule: schedule, freeBytesBefore: freeBytesBefore,
            freeBytesAfter: freeBytesAfter, actions: actions, reports: reports)
    }

    // MARK: Reading the disk

    private func readSnapshot(
        schedule: GarbageCollectionSchedule, freeBytes: Int, goneWorkspaceIDs: [String], deletion: ConfinedDeletion,
        stageDeletion: ConfinedDeletion?, records: RecordReader
    ) throws -> GarbageCollectionSnapshot {
        let sessions = SessionStore(paths: paths)
        return GarbageCollectionSnapshot(
            now: now(), schedule: schedule, freeBytes: freeBytes, goneWorkspaceIDs: goneWorkspaceIDs,
            workspaces: try readWorkspaces(
                deletion: deletion, liveSessionAppPaths: readLiveSessionAppPaths(sessions, records: records),
                records: records),
            packageFolders: try schedule == .weekly ? readPackageFolders(deletion: deletion) : [],
            isPackageCacheInUse: packageCacheLocks().contains { records.isHeld($0).isHeld },
            records: try readJobRecords(deletion: deletion, records: records)
                + readSessionRecords(sessions, deletion: deletion, records: records),
            stages: try StageFolders.read(paths: paths, askLock: records.isHeld),
            sessionStages: try readSessionStages(sessions, stageDeletion: stageDeletion, records: records))
    }

    /// With `liveSessionAppPaths` unknown (nil), every workspace counts as one that a live session uses.
    private func readWorkspaces(
        deletion: ConfinedDeletion, liveSessionAppPaths: [String]?, records: RecordReader
    ) throws -> [WorkspaceSnapshot] {
        let store = WorkspaceStore(paths: paths)
        let locks = LockTable(paths: paths)
        return try store.listWorkspaceIDs().map { id in
            let layout = store.layout(for: id)
            let (meta, isMetaRefused) = records.read { try store.readMeta(id) }
            let jobLock = records.isHeld(locks.workspaceLock(workspaceID: id.rawValue))
            let hasDerivedData = FileManager.default.fileExists(atPath: layout.derivedDataDirectory.path)
            let directoryPrefix = layout.directory.path + "/"
            return WorkspaceSnapshot(
                id: id.rawValue,
                client: meta?.recordedClient ?? .agent,
                lastUsedAt: meta?.lastUsedAt,
                totalBytes: try deletion.allocatedSize(of: "workspaces/\(id)"),
                derivedDataBytes: try hasDerivedData ? deletion.allocatedSize(of: "workspaces/\(id)/DerivedData") : nil,
                results: try readResultsFolders(of: id, layout: layout, deletion: deletion, records: records),
                isJobLockHeld: jobLock.isHeld,
                hasLiveSession: liveSessionAppPaths?.contains { $0.hasPrefix(directoryPrefix) } ?? true,
                unopenedFileReason: isMetaRefused
                    ? "its meta.json cannot be opened" : jobLock.isRefused ? StageFolders.unopenedLockReason : nil)
        }
    }

    /// Leaves out a folder whose result.json cannot be opened, so that no rule deletes it.
    private func readResultsFolders(
        of id: WorkspaceID, layout: WorkspaceLayout, deletion: ConfinedDeletion, records: RecordReader
    ) throws -> [ResultsFolderSnapshot] {
        let jobs = JobStore(paths: paths)
        let folderNames = (try? FileManager.default.contentsOfDirectory(atPath: layout.resultsDirectory.path)) ?? []
        return try folderNames.compactMap { JobID(validating: $0) }.compactMap { jobID in
            let (result, isRefused) = records.read { try jobs.readResult(jobID) }
            if isRefused { return nil }
            return ResultsFolderSnapshot(
                jobID: jobID.rawValue,
                bytes: try deletion.allocatedSize(of: "workspaces/\(id)/results/\(jobID)"),
                outcome: result?.outcome,
                finishedAt: result?.finishedAt)
        }
    }

    private func readPackageFolders(deletion: ConfinedDeletion) throws -> [PackageFolderSnapshot] {
        try Self.packageFolderPaths.map {
            PackageFolderSnapshot(path: $0, bytes: try deletion.allocatedSize(of: $0))
        }
    }

    private func readJobRecords(deletion: ConfinedDeletion, records: RecordReader) throws -> [RecordSnapshot] {
        let jobs = JobStore(paths: paths)
        return try jobs.listJobIDs().map { id in
            let status = records.read { try jobs.readStoredStatus(id) }.value
            let isEnded = status?.state.isTerminal == true && !records.isHeld(jobs.runnerLock(for: id)).isHeld
            return RecordSnapshot(
                path: "jobs/\(id)", bytes: try deletion.allocatedSize(of: "jobs/\(id)"),
                endedAt: isEnded ? status?.updatedAt : nil)
        }
    }

    private func readSessionRecords(_ sessions: SessionStore, deletion: ConfinedDeletion, records: RecordReader) throws -> [RecordSnapshot] {
        try sessions.listSessionIDs().map { id in
            let status = records.read { try sessions.readStoredStatus(id) }.value
            let isEnded = status?.state == .ended && !records.isHeld(sessions.sessionLock(for: id)).isHeld
            return RecordSnapshot(
                path: "sessions/\(id)", bytes: try deletion.allocatedSize(of: "sessions/\(id)"),
                endedAt: isEnded ? status?.updatedAt : nil)
        }
    }

    /// The folders under `sessions/` of the stage root. A folder whose session has no readable state counts as ended.
    /// Like `readLiveSessionAppPaths`, it asks the lock without creating its file.
    private func readSessionStages(
        _ sessions: SessionStore, stageDeletion: ConfinedDeletion?, records: RecordReader
    ) throws -> [SessionStageSnapshot] {
        let sessionStagesDirectory = paths.stageRoot.appending(path: MacTestPaths.sessionStagesFolderName)
        let folderNames = (try? FileManager.default.contentsOfDirectory(atPath: sessionStagesDirectory.path)) ?? []
        return try folderNames.compactMap { SessionID(validating: $0) }.map { id in
            let (status, isRefused) = records.read { try sessions.readStoredStatus(id) }
            let isSessionLive =
                isRefused || records.isHeld(sessions.sessionLock(for: id)).isHeld
                || (status != nil && status?.state != .ended)
            let path = MacTestPaths.sessionStageRelativePath(id: id.rawValue)
            return SessionStageSnapshot(
                sessionID: id.rawValue, bytes: try stageDeletion?.allocatedSize(of: path) ?? 0, isSessionLive: isSessionLive)
        }
    }

    /// The app paths of sessions that are not ended: their keeper runs, or it is still starting.
    /// Reads the stored status and asks `LockAcquisition.isHeldWithoutCreatingFile` instead of `SessionStore.readStatus`, which creates lock files.
    /// Nil when the state of a session whose keeper runs cannot be opened: its app may be in any workspace.
    private func readLiveSessionAppPaths(_ sessions: SessionStore, records: RecordReader) throws -> [String]? {
        var appPaths: [String] = []
        for id in try sessions.listSessionIDs() {
            let (status, isRefused) = records.read { try sessions.readStoredStatus(id) }
            let isKeeperRunning = { records.isHeld(sessions.sessionLock(for: id)).isHeld }
            if isRefused && isKeeperRunning() { return nil }
            guard let status, status.state != .ended else { continue }
            let isStartingKeeper =
                status.state == .starting
                && now().timeIntervalSince(status.updatedAt) < SessionStore.keeperStartGraceSeconds
            if isStartingKeeper || isKeeperRunning() { appPaths.append(status.app.path) }
        }
        return appPaths
    }

    private func readLibraryReports() throws -> [DirectoryReport] {
        let library = try ConfinedDeletion(root: homeDirectory)
        return try Self.libraryReports.map { report in
            let url = homeDirectory.appending(path: report.relativePath, directoryHint: .isDirectory)
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            return DirectoryReport(
                name: report.name, path: url.path, bytes: try library.allocatedSize(of: report.relativePath),
                count: entries.count)
        }
    }

    // MARK: Carrying out

    private func carryOut(
        _ actions: [PlannedAction], macTestDeletion: ConfinedDeletion, stageDeletion: ConfinedDeletion?
    ) throws -> [PlannedAction] {
        try actions.map { action in
            let outcome =
                action.decision == .delete
                ? performDeletion(action, macTestDeletion: macTestDeletion, stageDeletion: stageDeletion) : action
            try LogFile.appendLine(describe(outcome), to: paths.gcLogFile)
            return outcome
        }
    }

    /// Holds the workspace's job lock (or the build and package slot locks for the package wipe) for the whole
    /// deletion. A stage
    /// action deletes in the stage root; everything else deletes in the mac-test root.
    private func performDeletion(
        _ action: PlannedAction, macTestDeletion: ConfinedDeletion, stageDeletion: ConfinedDeletion?
    ) -> PlannedAction {
        do {
            guard let deletion = action.root == .stage ? stageDeletion : macTestDeletion else {
                return action.skipped(because: "could not delete: the stage root does not exist")
            }
            var heldLocks: [HeldLock] = []
            defer { heldLocks.forEach { $0.release() } }
            for lock in locksToHold(for: action) {
                guard let acquired = try LockAcquisition.tryAcquire(lock, holder: nil) else {
                    return action.skipped(because: "\(lock.name) is in use")
                }
                heldLocks.append(acquired)
            }

            beforeDeletion(action)
            try moveToTrash(action, using: deletion)
            return action
        } catch {
            return action.skipped(because: "could not delete: \(error)")
        }
    }

    private func locksToHold(for action: PlannedAction) -> [NamedLock] {
        switch action.rule {
        case .goneWorkspace, .staleWorkspace, .oldResults, .ciDerivedData, .lowDiskDerivedData:
            let workspaceID = action.path.split(separator: "/")[1]
            return [LockTable(paths: paths).workspaceLock(workspaceID: String(workspaceID))]
        case .packagesWipe:
            return packageCacheLocks()
        case .stageOfRemovedWorkspace, .staleStage:
            return [LockTable(paths: paths).workspaceLock(workspaceID: action.path)]
        case .oldRecords, .sessionStageOfEndedSession:
            return []
        }
    }

    /// The locks under which a tool reads or writes the package caches.
    private func packageCacheLocks() -> [NamedLock] {
        ([Resource.build] + Resource.packageSlots).map { LockTable(paths: paths).lock(for: $0) }
    }

    private func moveToTrash(_ action: PlannedAction, using deletion: ConfinedDeletion) throws {
        guard action.rule == .packagesWipe else {
            _ = try deletion.moveToTrash(action.path)
            return
        }
        let folder = paths.root.appending(path: action.path, directoryHint: .isDirectory)
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            _ = try deletion.moveToTrash("\(action.path)/\(name)")
        }
    }

    // MARK: gc.log

    private func describe(_ action: PlannedAction) -> String {
        "\(timestamp()) \(action.decision.rawValue) rule=\(action.rule.rawValue) path=\(action.displayPath) "
            + "bytes=\(action.bytes) reason=\(action.reason)"
    }

    private func appendSummaryLine(
        schedule: GarbageCollectionSchedule, isDryRun: Bool, actions: [PlannedAction]
    ) throws {
        let deleted = actions.filter { $0.decision == .delete }
        let freedBytes = deleted.reduce(0) { $0 + $1.bytes }
        let line =
            "\(timestamp()) gc finished \(Self.summaryMarker(schedule: schedule, isDryRun: isDryRun)) "
            + "deleted=\(deleted.count) skipped=\(actions.count - deleted.count) freed_bytes=\(freedBytes)"
        try LogFile.appendLine(line, to: paths.gcLogFile)
    }

    private func timestamp() -> String {
        now().formatted(.iso8601)
    }
}

/// Reads the records and asks the locks that gc decides from. A missing or damaged one reads as nil. One that macOS refuses to open is
/// also remembered, because what it decides about is unknown and must be kept.
private final class RecordReader {
    private(set) var refusals: Set<String> = []

    func isHeld(_ lock: NamedLock) -> (isHeld: Bool, isRefused: Bool) {
        var isRefused = false
        let isHeld = LockAcquisition.isHeldWithoutCreatingFile(lock) { refusal in
            self.refusals.insert(refusal)
            isRefused = true
        }
        return (isHeld, isRefused)
    }

    func read<Value>(_ read: () throws -> Value?) -> (value: Value?, isRefused: Bool) {
        do {
            return (try read(), false)
        } catch let refusal as RefusedFileAccess.LastingRefusal {
            refusals.insert(refusal.description)
            return (nil, true)
        } catch {
            return (nil, false)
        }
    }
}
