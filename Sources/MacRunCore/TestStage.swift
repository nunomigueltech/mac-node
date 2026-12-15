import Foundation

/// One workspace's stage as found on disk.
struct StageUsage: Equatable {
    let workspaceID: String
    let bytes: Int
    /// `.distantPast` for a stage without a `.last-used` file, so it counts as the oldest.
    let lastUsedAt: Date
}

enum TestStagePlan: Equatable {
    case proceed(evicting: [String])
    case refuse(String)
}

/// Decides which other workspaces' stages to evict so that staging leaves the internal disk enough free space
/// and keeps all stages within their total cap. Pure: the caller measures and deletes.
enum TestStagePlanner {
    static let minimumFreeBytesAfterStaging = 20 * 1_000_000_000
    static let maximumTotalStageBytes = 20 * 1_000_000_000

    static func plan(
        productBytes: Int, currentStageBytes: Int, freeBytes: Int, otherStages: [StageUsage]
    ) -> TestStagePlan {
        guard productBytes <= maximumTotalStageBytes else {
            return .refuse(
                "The test products are \(describe(bytes: productBytes)), more than the "
                    + "\(describe(bytes: maximumTotalStageBytes)) that all stages together may hold. "
                    + "Make the test products smaller, then retry.")
        }
        let neededBytes = max(0, productBytes - currentStageBytes)
        var leastRecentlyUsedFirst = otherStages.sorted { ($0.lastUsedAt, $0.workspaceID) < ($1.lastUsedAt, $1.workspaceID) }
        var remainingBytes = otherStages.reduce(0) { $0 + $1.bytes }
        var evicting: [String] = []
        var evictedBytes = 0

        while true {
            let hasEnoughFreeSpace = freeBytes + evictedBytes - neededBytes >= minimumFreeBytesAfterStaging
            let isWithinCap = productBytes + remainingBytes <= maximumTotalStageBytes
            if hasEnoughFreeSpace && isWithinCap { return .proceed(evicting: evicting) }
            guard !leastRecentlyUsedFirst.isEmpty else { break }
            let oldest = leastRecentlyUsedFirst.removeFirst()
            evicting.append(oldest.workspaceID)
            evictedBytes += oldest.bytes
            remainingBytes -= oldest.bytes
        }
        return .refuse(
            "The internal disk has \(describe(bytes: freeBytes)) free; staging \(describe(bytes: productBytes)) "
                + "of test products would leave less than the \(describe(bytes: minimumFreeBytesAfterStaging)) "
                + "minimum. Free space on the Mac's internal disk, then retry.")
    }

    static func describe(bytes: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .decimal
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: Int64(bytes))
    }
}

// MARK: - Stages on disk

enum StageFolders {
    /// Every folder under the stage root named like a workspace id; other names, such as `.trash`, are ignored.
    /// A missing stage root has no stages.
    static func read(in stageRoot: URL) throws -> [StageUsage] {
        guard let entryNames = try? FileManager.default.contentsOfDirectory(atPath: stageRoot.path(percentEncoded: false))
        else { return [] }
        let stageDeletion = try ConfinedDeletion.stageRoot(stageRoot)
        return try entryNames.compactMap { WorkspaceID(validating: $0) }.map { id in
            StageUsage(
                workspaceID: id.rawValue, bytes: try stageDeletion.allocatedSize(of: id.rawValue),
                lastUsedAt: readLastUsedAt(of: id, in: stageRoot))
        }
    }

    private static func readLastUsedAt(of id: WorkspaceID, in stageRoot: URL) -> Date {
        let marker = stageRoot.appending(path: "\(id)/\(lastUsedFileName)")
        let modificationDate = try? marker.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return modificationDate ?? .distantPast
    }
}

enum InternalDisk {
    /// Free bytes of the volume holding the stage root, or of the home folder's volume while no stage root exists.
    static func readFreeBytes(stageRoot: URL, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> Int {
        let hasStageRoot = FileManager.default.fileExists(atPath: stageRoot.path(percentEncoded: false))
        return try GarbageCollector.readFreeDiskBytes(of: hasStageRoot ? stageRoot : homeDirectory)
    }

    static func readStageBytes(stageRoot: URL) throws -> Int {
        try StageFolders.read(in: stageRoot).reduce(0) { $0 + $1.bytes }
    }
}

// MARK: - Staging in a job

fileprivate let lastUsedFileName = ".last-used"
private let homebrewRsyncPath = "/opt/homebrew/bin/rsync"

extension JobExecution {
    /// A macOS UI test runner built on the external volume asks for access to a removable volume and hangs
    /// until someone answers; run from a copy on the internal disk it does not ask.
    func runsFromStage(_ kind: TestKind) -> Bool {
        request.platform == .macos && (kind == .ui || kind == .all)
    }

    /// Copies the products the .xctestrun refers to into this workspace's stage and returns the staged
    /// .xctestrun. Runs inside the job's workspace lock, which `execute` takes for the whole job.
    func stageTestProducts(forXctestrun xctestrun: URL) throws -> URL {
        let productFolders = try TestPlanning.productFolders(fromXctestrun: Data(contentsOf: xctestrun))
        try FileManager.default.createDirectory(at: paths.stageRoot, withIntermediateDirectories: true)
        let stageDeletion = try ConfinedDeletion.stageRoot(paths.stageRoot)

        let productBytes = try measureProducts(productFolders)
        let currentStageBytes = try stageDeletion.allocatedSize(of: workspaceID.rawValue)
        try makeRoomForStage(
            productBytes: productBytes, currentStageBytes: currentStageBytes, using: stageDeletion)

        let stageDirectory = paths.stageRoot.appending(path: workspaceID.rawValue, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stageDirectory, withIntermediateDirectories: true)
        let startedAt = now()
        try copyProducts(productFolders, xctestrun: xctestrun, to: stageDirectory)
        try Data().write(to: stageDirectory.appending(path: lastUsedFileName))

        let seconds = String(format: "%.2f", now().timeIntervalSince(startedAt))
        log(
            "Staged \(TestStagePlanner.describe(bytes: productBytes)) of test products to "
                + "\(stageDirectory.path(percentEncoded: false)) in \(seconds) s")
        return stageDirectory.appending(path: xctestrun.lastPathComponent)
    }

    private var productsDirectory: URL {
        layout.derivedDataDirectory.appending(path: "Build/Products", directoryHint: .isDirectory)
    }

    private func measureProducts(_ productFolders: [String]) throws -> Int {
        let macTestRoot = try ConfinedDeletion.macTestRoot(paths.root)
        let productsPath = "workspaces/\(workspaceID)/DerivedData/Build/Products"
        return try productFolders.reduce(0) { $0 + (try macTestRoot.allocatedSize(of: "\(productsPath)/\($1)")) }
    }

    private func copyProducts(_ productFolders: [String], xctestrun: URL, to stageDirectory: URL) throws {
        let includes = productFolders.map { "--include=/\($0)/***" } + ["--include=/\(xctestrun.lastPathComponent)"]
        let source = productsDirectory.path + "/"
        let destination = stageDirectory.path + "/"
        let arguments = ["-a", "--delete", "--delete-excluded"] + includes + ["--exclude=*", source, destination]
        _ = try captureOutput(homebrewRsyncPath, arguments)
    }

    // MARK: Making room

    /// Evicts other workspaces' stages, least recently used first, as the plan says. A stage whose workspace is
    /// in a job is left alone and the plan is made again without it.
    private func makeRoomForStage(productBytes: Int, currentStageBytes: Int, using stageDeletion: ConfinedDeletion) throws {
        var busyWorkspaceIDs = Set<String>()
        while true {
            let otherStages = try StageFolders.read(in: paths.stageRoot)
                .filter { $0.workspaceID != workspaceID.rawValue && !busyWorkspaceIDs.contains($0.workspaceID) }
            let plan = TestStagePlanner.plan(
                productBytes: productBytes, currentStageBytes: currentStageBytes,
                freeBytes: try readFreeBytes(paths.stageRoot), otherStages: otherStages)
            switch plan {
            case .refuse(let message):
                throw JobVerdict(outcome: .error, message: message)
            case .proceed(let evictingIDs):
                guard let busyID = try evictUntilBusy(evictingIDs, using: stageDeletion) else { return }
                busyWorkspaceIDs.insert(busyID)
            }
        }
    }

    /// Returns the id of the first stage that could not be evicted because its workspace is busy.
    private func evictUntilBusy(_ workspaceIDs: [String], using stageDeletion: ConfinedDeletion) throws -> String? {
        for evictedID in workspaceIDs {
            guard let jobLock = try LockAcquisition.tryAcquire(
                locks.workspaceLock(workspaceID: evictedID), holder: nil)
            else { return evictedID }
            defer { jobLock.release() }
            try evictStage(of: evictedID, using: stageDeletion)
        }
        return nil
    }

    private func evictStage(of evictedID: String, using stageDeletion: ConfinedDeletion) throws {
        let bytes = try stageDeletion.allocatedSize(of: evictedID)
        _ = try stageDeletion.moveToTrash(evictedID)
        try stageDeletion.emptyTrash()
        let size = TestStagePlanner.describe(bytes: bytes)
        log("Evicted the stage of workspace \(evictedID) (\(size))")
        try LogFile.appendLine(
            "\(now().formatted(.iso8601)) delete rule=stage-eviction path=stage/\(evictedID) bytes=\(bytes) "
                + "reason=room for the test products of workspace \(workspaceID)",
            to: paths.gcLogFile)
    }
}
