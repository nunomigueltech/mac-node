import Foundation
import Testing

@testable import MacRunCore

private let testManagerContainer = "Library/Daemon Containers/0A1B2C3D-TEST"
private let attachments = "\(testManagerContainer)/Data/tmp/Attachments"
private let appTmp = "Library/Containers/dev.macnode.fixture/Data/tmp"
private let runnerTmp = "Library/Containers/dev.macnode.fixtureUITests.xctrunner/Data/tmp"
private let stagedWorkspaceID = "0123456789abcdef"

private func writeFile(_ data: Data, to file: URL) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: file)
}

private func writePropertyList(_ entries: [String: String], to file: URL) throws {
    try writeFile(PropertyListSerialization.data(fromPropertyList: entries, format: .xml, options: 0), to: file)
}

/// The files of a fake builder home and test stage.
extension MacTestPaths {
    func addStagedApp(_ name: String, bundleID: String) throws {
        try writePropertyList(
            ["CFBundleIdentifier": bundleID],
            to: stageRoot.appending(path: "\(stagedWorkspaceID)/Debug/\(name).app/Contents/Info.plist"))
    }

    func addTestManagerContainer() throws {
        try writePropertyList(
            ["MCMMetadataIdentifier": "com.apple.testmanagerd"],
            to: homeDirectory.appending(path: "\(testManagerContainer)/.com.apple.containermanagerd.metadata.plist"))
    }

    func addHomeFile(_ relativePath: String, modifiedHoursAgo: Double, before time: Date = Date()) throws {
        let file = homeDirectory.appending(path: relativePath)
        try writeFile(Data("temporary".utf8), to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: time.addingTimeInterval(-modifiedHoursAgo * 3600)], ofItemAtPath: file.path)
    }

    func existsInHome(_ relativePath: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: homeDirectory.appending(path: relativePath).path)) != nil
    }

    var gcLog: String { (try? String(contentsOf: gcLogFile, encoding: .utf8)) ?? "" }
}

private final class Lines: @unchecked Sendable {
    private let stateLock = NSLock()
    private var recorded: [String] = []

    var values: [String] { stateLock.withLock { recorded } }

    func add(_ line: String) {
        stateLock.withLock { recorded.append(line) }
    }
}

@Suite struct TestFileFoldersTests {
    private let root: URL
    private let paths: MacTestPaths
    private let log = Lines()
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        paths = makeTestPaths(root: root)
        try FileManager.default.createDirectory(at: paths.homeDirectory, withIntermediateDirectories: true)
    }

    private func addHomeFile(_ relativePath: String, modifiedHoursAgo: Double) throws {
        try paths.addHomeFile(relativePath, modifiedHoursAgo: modifiedHoursAgo, before: now)
    }

    private func clean(sessionAppBundleID: String? = nil) {
        TestFileFolders(paths: paths, now: { [now] in now })
            .deleteOldEntries(sessionAppBundleID: sessionAppBundleID, log: log.add)
    }

    @Test func deletesEntriesOverADayOldWhateverTheirNameAndKeepsNewerOnes() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try paths.addStagedApp("Fixture", bundleID: "dev.macnode.fixture")
        try paths.addStagedApp("FixtureUITests-Runner", bundleID: "dev.macnode.fixtureUITests.xctrunner")
        try paths.addTestManagerContainer()
        for folder in [attachments, appTmp, runnerTmp] {
            try addHomeFile("\(folder)/any name at all", modifiedHoursAgo: 24.01)
            try addHomeFile("\(folder)/recent", modifiedHoursAgo: 23.99)
        }

        clean()

        for folder in [attachments, appTmp, runnerTmp] {
            #expect(!paths.existsInHome("\(folder)/any name at all"))
            #expect(paths.existsInHome("\(folder)/recent"))
        }
        #expect(!paths.existsInHome(".trash"))
        #expect(log.values.count == 3)
        #expect(log.values.allSatisfy { $0.hasSuffix(": 1 entries older than 24 hours") })
        let gcLogLines = paths.gcLog.split(separator: "\n")
        #expect(gcLogLines.count == 3)
        #expect(gcLogLines.contains { $0.contains(" delete rule=test-file-cleanup path=~/\(appTmp) reason=") })
    }

    @Test func agesAHarnessFolderOfADesktopAppOnlyAsAWhole() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addHomeFile("\(appTmp)/harness-saved/old", modifiedHoursAgo: 48)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-3600)],
            ofItemAtPath: paths.homeDirectory.appending(path: "\(appTmp)/harness-saved").path)

        clean(sessionAppBundleID: "dev.macnode.fixture")

        #expect(paths.existsInHome("\(appTmp)/harness-saved/old"))
    }

    @Test func cleansTheContainerOfASessionsAppThatIsInNoStage() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addHomeFile("\(appTmp)/old", modifiedHoursAgo: 48)

        clean(sessionAppBundleID: "dev.macnode.fixture")

        #expect(!paths.existsInHome("\(appTmp)/old"))
    }

    @Test func retriesWhatAnEarlierDeletionLeftInAFoldersTrash() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try paths.addStagedApp("Fixture", bundleID: "dev.macnode.fixture")
        try addHomeFile("\(appTmp)/.trash/leftover", modifiedHoursAgo: 1)

        clean()

        #expect(!paths.existsInHome("\(appTmp)/.trash/leftover"))
        #expect(log.values.count == 1)
    }

    @Test(arguments: ["..", ".", "../Preferences", "a/b", "", "has space"])
    func ignoresAHostileBundleID(bundleID: String) throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try paths.addStagedApp("Fixture", bundleID: bundleID)
        try addHomeFile("Library/Data/tmp/old", modifiedHoursAgo: 48)
        try addHomeFile("Library/Containers/Data/tmp/old", modifiedHoursAgo: 48)

        clean()
        clean(sessionAppBundleID: bundleID)

        #expect(log.values.isEmpty)
        #expect(paths.existsInHome("Library/Data/tmp/old"))
        #expect(paths.existsInHome("Library/Containers/Data/tmp/old"))
    }

    @Test(arguments: ["Library/Containers/dev.macnode.fixture", appTmp])
    func refusesASymbolicLinkAndStillCleansTheOtherFolders(linkPath: String) throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try paths.addStagedApp("Fixture", bundleID: "dev.macnode.fixture")
        try paths.addTestManagerContainer()
        try addHomeFile("\(attachments)/old", modifiedHoursAgo: 48)
        let target = root.appending(path: "outside", directoryHint: .isDirectory)
        let kept = target.appending(path: "\(appTmp.dropFirst(linkPath.count))/keep")
        try writeFile(Data("keep".utf8), to: kept)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-48 * 3600)], ofItemAtPath: kept.path)
        let link = paths.homeDirectory.appending(path: linkPath)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        clean()

        #expect(!paths.existsInHome("\(attachments)/old"))
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(log.values.contains { $0.hasPrefix("Could not clean ~/\(appTmp): ") })
    }

    @Test func aFolderThatCannotBeDeletedFromDoesNotStopTheOthers() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try paths.addStagedApp("Fixture", bundleID: "dev.macnode.fixture")
        try paths.addTestManagerContainer()
        try addHomeFile("\(attachments)/old", modifiedHoursAgo: 48)
        try addHomeFile("\(appTmp)/old", modifiedHoursAgo: 48)
        // A file where the folder's trash belongs stops every deletion in that folder.
        try addHomeFile("\(attachments)/.trash", modifiedHoursAgo: 48)

        clean()

        #expect(paths.existsInHome("\(attachments)/old"))
        #expect(!paths.existsInHome("\(appTmp)/old"))
        #expect(log.values.contains { $0.hasPrefix("Could not clean ~/\(attachments): ") })
    }

    @Test func anUnreadableDirectoryDoesNotKeepTheOtherOldEntriesOfItsFolder() throws {
        let folder = paths.homeDirectory.appending(path: appTmp)
        defer {
            // The deletion may have moved the directory to the folder's trash before it failed.
            let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
            while let entry = enumerator?.nextObject() as? URL {
                if entry.lastPathComponent.hasSuffix("unreadable") {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entry.path)
                }
            }
            try? FileManager.default.removeItem(at: root)
        }
        try paths.addStagedApp("Fixture", bundleID: "dev.macnode.fixture")
        try addHomeFile("\(appTmp)/unreadable/inside", modifiedHoursAgo: 48)
        try addHomeFile("\(appTmp)/old", modifiedHoursAgo: 48)
        let unreadable = folder.appending(path: "unreadable").path
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-48 * 3600), .posixPermissions: 0], ofItemAtPath: unreadable)

        clean()

        #expect(!paths.existsInHome("\(appTmp)/old"))
        #expect(log.values.count == 1)
        #expect(log.values.allSatisfy { $0.hasPrefix("Could not clean ~/\(appTmp): ") })
    }
}

// MARK: - Hidden copies

private func copyTmp(_ name: String) -> String { "Library/Containers/com.carrelwriter.\(name)/Data/tmp" }

@Suite struct TestFileCleanupOfCopiesTests {
    private let environment: SessionTestEnvironment
    private let log = Lines()

    init() throws {
        environment = try SessionTestEnvironment()
    }

    private var paths: MacTestPaths { environment.paths }

    private func addHomeFile(_ relativePath: String, modifiedHoursAgo: Double) throws {
        try paths.addHomeFile(relativePath, modifiedHoursAgo: modifiedHoursAgo, before: sessionTestStart)
    }

    private func cleanUITestCopies(isInterrupted: () -> Bool = { false }) throws {
        let holder = LockHolder(jobID: "job", client: .agent, since: sessionTestStart)
        let slots = CopySlots(locks: environment.locks, holder: holder, now: { sessionTestStart })
        try TestFileFolders(paths: paths, now: { sessionTestStart })
            .deleteOldEntriesOfUITestCopies(in: slots, isInterrupted: isInterrupted, log: log.add)
    }

    private func addOldFileForEveryCopy() throws {
        for number in 1...8 {
            try addHomeFile("\(copyTmp("uitest-\(number)"))/old", modifiedHoursAgo: 48)
        }
    }

    private var numbersOfCopiesWithTheOldFile: [Int] {
        (1...8).filter { paths.existsInHome("\(copyTmp("uitest-\($0)"))/old") }
    }

    @Test func deletesWhatIsOverADayOldOfEveryUITestCopyAndNothingElse() throws {
        try addOldFileForEveryCopy()
        try addHomeFile("\(copyTmp("uitest-1"))/recent", modifiedHoursAgo: 23.99)
        try addHomeFile("\(copyTmp("live-1"))/old", modifiedHoursAgo: 48)
        try addHomeFile("Library/Containers/com.carrelwriter/Data/tmp/old", modifiedHoursAgo: 48)

        try cleanUITestCopies()

        #expect(numbersOfCopiesWithTheOldFile == [])
        #expect(paths.existsInHome("\(copyTmp("uitest-1"))/recent"))
        #expect(paths.existsInHome("\(copyTmp("live-1"))/old"))
        #expect(paths.existsInHome("Library/Containers/com.carrelwriter/Data/tmp/old"))
        #expect(paths.gcLog.contains("delete rule=test-file-cleanup path=~/\(copyTmp("uitest-8")) "))
        let areAllFree = CopyUse.uiTest.slots.allSatisfy { !LockAcquisition.isHeld(environment.locks.lock(for: $0)) }
        #expect(areAllFree)
    }

    @Test(arguments: ["harness-saved", "harness-provided"])
    func agesWhatIsInAHarnessFolderThatIsItselfNew(folder: String) throws {
        let path = "\(copyTmp("uitest-1"))/\(folder)"
        try addHomeFile("\(path)/old", modifiedHoursAgo: 48)
        try addHomeFile("\(path)/recent", modifiedHoursAgo: 1)

        try cleanUITestCopies()

        #expect(!paths.existsInHome("\(path)/old"))
        #expect(paths.existsInHome("\(path)/recent"))
        #expect(log.values == ["Deleted from the hidden copies: 1 entries older than 24 hours"])
    }

    @Test func logsOneTotalForAllCopiesAndALineForEachFolderInGCLog() throws {
        try addOldFileForEveryCopy()

        try cleanUITestCopies()

        #expect(log.values == ["Deleted from the hidden copies: 8 entries older than 24 hours"])
        #expect(paths.gcLog.split(separator: "\n").count == 8)
    }

    @Test func leavesTheCopyOfAHeldSlot() throws {
        try addOldFileForEveryCopy()
        let held = try environment.holdResource(
            .uiCopySlot2, as: LockHolder(jobID: "other", client: .agent, since: sessionTestStart))
        defer { held.release() }

        try cleanUITestCopies()

        #expect(numbersOfCopiesWithTheOldFile == [2])
    }

    @Test func leavesTheSharedCopiesToAWaitingLiveSession() throws {
        try addOldFileForEveryCopy()
        let keeper = try environment.addWaitingSession(
            "20231114-221320-aaaaaa", waitingFor: CopyUse.live.slots.map(\.rawValue))
        defer { keeper.release() }

        try cleanUITestCopies()

        #expect(numbersOfCopiesWithTheOldFile == [5, 6, 7, 8])
    }

    @Test func cleansNothingOnceTheJobIsInterrupted() throws {
        try addOldFileForEveryCopy()

        try cleanUITestCopies(isInterrupted: { true })

        #expect(numbersOfCopiesWithTheOldFile == Array(1...8))
    }

    @Test func startsNoFurtherCopyAfterAnInterruption() throws {
        try addOldFileForEveryCopy()

        try cleanUITestCopies(isInterrupted: { !paths.gcLog.isEmpty })

        #expect(numbersOfCopiesWithTheOldFile == Array(2...8))
    }

    @Test(arguments: ["", "/harness-saved", "/harness-provided"])
    func refusesAPlantedLinkAndStillCleansTheOtherCopies(below: String) throws {
        let linkPath = copyTmp("uitest-1") + below
        try addHomeFile("outside/kept", modifiedHoursAgo: 48)
        try addHomeFile("\(copyTmp("uitest-2"))/old", modifiedHoursAgo: 48)
        let link = paths.homeDirectory.appending(path: linkPath)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: paths.homeDirectory.appending(path: "outside"))

        try cleanUITestCopies()

        #expect(paths.existsInHome("outside/kept"))
        #expect(!paths.existsInHome("\(copyTmp("uitest-2"))/old"))
        #expect(log.values.contains { $0.hasPrefix("Could not clean ~/\(linkPath): ") })
    }

    @Test func agesWhatIsInTheHarnessFoldersOfALiveCopy() throws {
        let path = "\(copyTmp("live-1"))/harness-provided"
        try addHomeFile("\(path)/old", modifiedHoursAgo: 48)

        TestFileFolders(paths: paths, now: { sessionTestStart })
            .deleteOldEntries(copyBundleID: "com.carrelwriter.live-1", log: log.add)

        #expect(!paths.existsInHome("\(path)/old"))
    }
}

// MARK: - In a job and a session

let oldTestFilePath = "\(appTmp)/old"

/// An old file in the container of an app that an earlier run staged.
func addOldTestFile(to paths: MacTestPaths, before time: Date = Date()) throws {
    try paths.addStagedApp("Fixture", bundleID: "dev.macnode.fixture")
    try paths.addHomeFile(oldTestFilePath, modifiedHoursAgo: 48, before: time)
}

@Suite struct TestFileCleanupInSessionTests {
    private func runSession(_ environment: SessionTestEnvironment, _ id: SessionID, onTimeRead: @escaping @Sendable () -> Void = {}) {
        _ = environment.makeKeeper(
            onSleep: { [store = environment.store] in try? store.requestEnd(id) }, onTimeRead: onTimeRead
        ).run(id)
    }

    @Test func aMacSessionCleansAtItsEndAfterTheAppStoppedAndWhileItHoldsTheDesktop() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let paths = environment.paths
        try addOldTestFile(to: paths, before: environment.clock.now)
        let observations = Lines()

        runSession(environment, id, onTimeRead: { [events = environment.events, locks = environment.locks] in
            guard !paths.existsInHome(oldTestFilePath), LockAcquisition.isHeld(locks.lock(for: .macDesktop)) else { return }
            observations.add(events.events.contains("macui terminate") ? "after the app stopped" : "too early")
        })

        #expect(observations.values.first == "after the app stopped")
        #expect(try String(contentsOf: environment.store.files(for: id).log, encoding: .utf8).contains("Deleted from ~/\(appTmp): 1 entries"))
        #expect(paths.gcLog.contains("path=~/\(appTmp) "))
    }

    @Test func aSessionThatNeverGotTheDesktopDeletesNothing() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        try addOldTestFile(to: environment.paths, before: environment.clock.now)
        let holder = LockHolder(jobID: "job-1", client: .agent, since: environment.clock.now)
        let desktopLock = try environment.holdResource(.macDesktop, as: holder)
        defer { desktopLock.release() }

        runSession(environment, id)

        #expect(environment.paths.existsInHome(oldTestFilePath))
    }
}
