import Foundation

/// The folders of builder's home where sandboxed test processes leave files that nothing else removes: the `tmp`
/// folder of the container of every app and UI test runner in a test stage, and the attachments folder of
/// `testmanagerd`. `TemporaryFolder` cannot reach them, because sandboxed processes ignore its suffix.
/// Old entries are deleted by the holder of `mac-desktop`, once its tests and app have stopped. The `tmp` folder of a
/// hidden copy's container is cleaned by the holder of the copy's slot.
/// Every path is relative to the home folder, and a symbolic link anywhere below it is refused.
struct TestFileFolders {
    private static let maximumEntryAgeSeconds: TimeInterval = 24 * 60 * 60
    private static let containersPath = "Library/Containers"
    private static let daemonContainersPath = "Library/Daemon Containers"
    private static let daemonContainerMetadataName = ".com.apple.containermanagerd.metadata.plist"
    private static let testManagerIdentifier = "com.apple.testmanagerd"
    /// Where the harness keeps the files of its open and save panels in a copy's `tmp` folder. Each gets a new
    /// folder for every file, so their own times stay new.
    private static let harnessFolderNames = ["harness-saved", "harness-provided"]

    let paths: MacTestPaths
    let now: @Sendable () -> Date

    /// Deletes what is older than a day, and what is in a folder's trash, logging each cleaned folder to `log`
    /// and gc.log. A folder that cannot be cleaned is logged, and the others still are cleaned. A session's app
    /// is in no test stage, so its bundle id is passed in.
    func deleteOldEntries(sessionAppBundleID: String? = nil, log: (String) -> Void) {
        let bundleIDs = readStagedBundleIDs().union([sessionAppBundleID].compactMap { $0 }).filter(Self.isSafeBundleID)
        var folderPaths = bundleIDs.sorted().map { "\(Self.containersPath)/\($0)/Data/tmp" }
        do {
            folderPaths = try findTestManagerAttachmentPaths() + folderPaths
        } catch {
            log("Could not clean ~/\(Self.daemonContainersPath): \(describeForUser(error))")
        }
        deleteOldEntries(inEach: folderPaths, log: log)
    }

    /// The same for the `tmp` folder of a hidden copy, live or of a UI test, which only the holder of its slot writes
    /// to, and for what is in the harness's folders there.
    func deleteOldEntries(copyBundleID: String, log: (String) -> Void) {
        guard Self.isSafeBundleID(copyBundleID) else { return }
        let temporaryPath = "\(Self.containersPath)/\(copyBundleID)/Data/tmp"
        let harnessPaths = Self.harnessFolderNames.map { "\(temporaryPath)/\($0)" }
        deleteOldEntries(inEach: [temporaryPath] + harnessPaths, log: log)
    }

    /// Cleans the container of every UI test copy whose slot is free.
    func deleteOldEntriesOfUITestCopies(
        in slots: CopySlots, isInterrupted: () -> Bool, log: (String) -> Void
    ) throws {
        try slots.holdEachFreeSlot(isInterrupted: isInterrupted) { slot in
            deleteOldEntries(
                copyBundleID: LiveCopy.bundleID(of: LiveCopy.supportedBundleID, for: .uiTest, in: slot), log: log)
        }
    }

    private func deleteOldEntries(inEach folderPaths: [String], log: (String) -> Void) {
        for path in folderPaths {
            do {
                try deleteOldEntries(in: path, log: log)
            } catch {
                log("Could not clean ~/\(path): \(describeForUser(error))")
            }
        }
    }

    /// The deletion is confined to the folder, so its trash is inside it: a trash in the home folder would be
    /// the user's own `~/.Trash`.
    private func deleteOldEntries(in path: String, log: (String) -> Void) throws {
        let home = try ConfinedDeletion(root: paths.homeDirectory)
        let cutoff = now().addingTimeInterval(-Self.maximumEntryAgeSeconds)
        let oldNames = try home.entries(in: path).filter { $0.modifiedAt < cutoff }.map(\.name)
        // What an earlier deletion moved to the folder's trash and was cut short before unlinking.
        let trashPath = "\(path)/\(ConfinedDeletion.trashName)"
        let entryCount = oldNames.count + (try home.entries(in: trashPath).count)
        guard entryCount > 0 else { return }

        try ConfinedDeletion(folder: path, below: paths.homeDirectory).delete(rootEntries: oldNames)
        try recordDeletion(from: path, entryCount: entryCount, log: log)
    }

    private func recordDeletion(from path: String, entryCount: Int, log: (String) -> Void) throws {
        let ageHours = Int(Self.maximumEntryAgeSeconds / 3600)
        let reason = "\(entryCount) entries older than \(ageHours) hours"
        log("Deleted from ~/\(path): \(reason)")
        do {
            try LogFile.appendLine(
                "\(now().formatted(.iso8601)) delete rule=test-file-cleanup path=~/\(path) reason=\(reason)",
                to: paths.gcLogFile)
        } catch {
            log("Could not add the cleaning of ~/\(path) to gc.log: \(describeForUser(error))")
        }
    }

    /// The containers of daemons are named by a UUID; their metadata tells whose they are. One whose metadata
    /// cannot be read belongs to another daemon or to nobody.
    private func findTestManagerAttachmentPaths() throws -> [String] {
        try ConfinedDeletion(root: paths.homeDirectory).entries(in: Self.daemonContainersPath)
            .map { "\(Self.daemonContainersPath)/\($0.name)" }
            .filter { readDaemonIdentifier(of: $0) == Self.testManagerIdentifier }
            .map { "\($0)/Data/tmp/Attachments" }
    }

    private func readDaemonIdentifier(of containerPath: String) -> String? {
        let metadata = paths.homeDirectory.appending(path: "\(containerPath)/\(Self.daemonContainerMetadataName)")
        return readPropertyList(at: metadata)?["MCMMetadataIdentifier"] as? String
    }

    /// The bundle ids of the apps in the product folders of every test stage. A UI test runner is one of them,
    /// with an id that ends in `.xctrunner`.
    private func readStagedBundleIDs() -> Set<String> {
        let stages = listContents(of: paths.stageRoot)
            .filter { WorkspaceID(validating: $0.lastPathComponent) != nil }
        let apps = stages.flatMap { listContents(of: $0) }.flatMap { listContents(of: $0) }
            .filter { $0.pathExtension == "app" }
        return Set(
            apps.compactMap { app in
                let infoPlist = BuiltAppLocation.infoPlistURL(ofApp: app, platform: .macos)
                return readPropertyList(at: infoPlist)?["CFBundleIdentifier"] as? String
            })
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
