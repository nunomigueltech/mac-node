import Foundation

/// A folder of `TestFileFolders` with something to delete, or one that could not be read.
struct TestFileFolderSnapshot: Equatable {
    /// Relative to the home folder.
    let path: String
    let oldEntryCount: Int
    let oldEntryBytes: Int
    /// Why the folder could not be read; nil when it was.
    let problem: String?
}

/// The folders of builder's home where sandboxed test processes leave files that nothing else removes: the `tmp`
/// folder of the container of every app and UI test runner in a test stage, and the attachments folder of
/// `testmanagerd`. `TemporaryFolder` cannot reach them, because sandboxed processes ignore its suffix.
/// Every path is relative to the home folder, and a symbolic link anywhere below it is refused.
struct TestFileFolders {
    private static let containersPath = "Library/Containers"
    private static let daemonContainersPath = "Library/Daemon Containers"
    private static let daemonContainerMetadataName = ".com.apple.containermanagerd.metadata.plist"
    private static let testManagerIdentifier = "com.apple.testmanagerd"

    let homeDirectory: URL
    let stageRoot: URL

    /// The folders that hold entries last modified before `cutoff` or something in their trash, and those that
    /// could not be read.
    func readSnapshots(stagedWorkspaceIDs: [String], modifiedBefore cutoff: Date) -> [TestFileFolderSnapshot] {
        var snapshots: [TestFileFolderSnapshot] = []
        var folderPaths = readBundleIDs(stagedBy: stagedWorkspaceIDs).sorted().map { "\(Self.containersPath)/\($0)/Data/tmp" }
        do {
            folderPaths = try findTestManagerAttachmentPaths() + folderPaths
        } catch {
            snapshots.append(unreadable(Self.daemonContainersPath, error))
        }
        for path in folderPaths {
            do {
                let entryPaths =
                    try listEntryNames(in: path, modifiedBefore: cutoff).map { "\(path)/\($0)" }
                    + listTrashEntryPaths(of: path)
                guard !entryPaths.isEmpty else { continue }
                let home = try ConfinedDeletion(root: homeDirectory)
                let bytes = try entryPaths.reduce(0) { $0 + (try home.allocatedSize(of: $1)) }
                snapshots.append(
                    TestFileFolderSnapshot(
                        path: path, oldEntryCount: entryPaths.count, oldEntryBytes: bytes, problem: nil))
            } catch {
                snapshots.append(unreadable(path, error))
            }
        }
        return snapshots
    }

    /// Deletes the entries of one folder that were last modified before `cutoff`, and what is in its trash. The deletion is confined to
    /// that folder, so its trash is inside it: a trash in the home folder would be the user's own `~/.Trash`.
    func deleteEntries(in path: String, modifiedBefore cutoff: Date) throws {
        let names = try listEntryNames(in: path, modifiedBefore: cutoff)
        try ConfinedDeletion(folder: path, below: homeDirectory).delete(rootEntries: names)
    }

    private func listEntryNames(in path: String, modifiedBefore cutoff: Date) throws -> [String] {
        try ConfinedDeletion(root: homeDirectory).entries(in: path)
            .filter { $0.modifiedAt < cutoff }
            .map(\.name)
    }

    /// What an earlier deletion moved to the folder's trash and was cut short before unlinking.
    private func listTrashEntryPaths(of path: String) throws -> [String] {
        let trashPath = "\(path)/\(ConfinedDeletion.trashName)"
        return try ConfinedDeletion(root: homeDirectory).entries(in: trashPath).map { "\(trashPath)/\($0.name)" }
    }

    private func unreadable(_ path: String, _ error: any Error) -> TestFileFolderSnapshot {
        TestFileFolderSnapshot(
            path: path, oldEntryCount: 0, oldEntryBytes: 0, problem: "could not read: \(describeForUser(error))")
    }

    /// The containers of daemons are named by a UUID; their metadata tells whose they are. One whose metadata
    /// cannot be read belongs to another daemon or to nobody.
    private func findTestManagerAttachmentPaths() throws -> [String] {
        try ConfinedDeletion(root: homeDirectory).entries(in: Self.daemonContainersPath)
            .map { "\(Self.daemonContainersPath)/\($0.name)" }
            .filter { readDaemonIdentifier(of: $0) == Self.testManagerIdentifier }
            .map { "\($0)/Data/tmp/Attachments" }
    }

    private func readDaemonIdentifier(of containerPath: String) -> String? {
        let metadata = homeDirectory.appending(path: "\(containerPath)/\(Self.daemonContainerMetadataName)")
        return readPropertyList(at: metadata)?["MCMMetadataIdentifier"] as? String
    }

    /// The bundle ids of the apps in the product folders of every test stage. A UI test runner is one of them,
    /// with an id that ends in `.xctrunner`.
    private func readBundleIDs(stagedBy workspaceIDs: [String]) -> Set<String> {
        let stages = workspaceIDs.map { stageRoot.appending(path: $0, directoryHint: .isDirectory) }
        let apps = stages.flatMap { listContents(of: $0) }.flatMap { listContents(of: $0) }
            .filter { $0.pathExtension == "app" }
        return Set(
            apps.compactMap { app in
                let infoPlist = BuiltAppLocation.infoPlistURL(ofApp: app, platform: .macos)
                return readPropertyList(at: infoPlist)?["CFBundleIdentifier"] as? String
            }.filter(Self.isSafeBundleID))
    }

    /// The id comes from a client's build and becomes a path component.
    private static func isSafeBundleID(_ bundleID: String) -> Bool {
        bundleID.wholeMatch(of: /[A-Za-z0-9.\-]+/) != nil && bundleID != "." && bundleID != ".."
    }

    private func listContents(of directory: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    }

    private func readPropertyList(at file: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}
