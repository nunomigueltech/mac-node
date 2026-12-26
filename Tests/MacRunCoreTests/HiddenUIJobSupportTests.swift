import Foundation
import Testing

@testable import MacRunCore

struct HiddenUIJobSupportTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "hidden-ui-\(UUID().uuidString)")
    private let workspace = "0123456789abcdef"

    @Test func generatedFolderTouchesOnlyWhatChangedAndDropsTheRest() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let package = folder.appending(path: "workspaces/\(workspace)/DerivedData/HiddenUI/package")
        try GeneratedFolder.write(["a/One.swift": Data("1".utf8), "Two.swift": Data("2".utf8)], into: package, under: folder)
        let unchanged = package.appending(path: "a/One.swift")
        let past = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: unchanged.path)

        try GeneratedFolder.write(["a/One.swift": Data("1".utf8)], into: package, under: folder)

        let attributes = try FileManager.default.attributesOfItem(atPath: unchanged.path)
        #expect(attributes[.modificationDate] as? Date == past)
        #expect(!FileManager.default.fileExists(atPath: package.appending(path: "Two.swift").path))
    }

    @Test func theDesktopsHolderLeavesTheCopiesOfAWorkspaceInAJobAlone() throws {
        let paths = MacTestPaths(root: folder, stageRoot: folder.appending(path: "stage"), userTemporaryDirectory: folder, homeDirectory: folder)
        try FileManager.default.createDirectory(at: paths.stageRoot.appending(path: workspace), withIntermediateDirectories: true)
        #expect(StageFolders.listFoldersInUseOffTheDesktop(paths: paths).isEmpty)

        let job = try #require(try LockAcquisition.tryAcquire(LockTable(paths: paths).workspaceLock(workspaceID: workspace), holder: nil))
        defer { job.release() }

        #expect(StageFolders.listFoldersInUseOffTheDesktop(paths: paths).map(\.lastPathComponent) == ["hidden-ui"])
    }

    @Test func parsesAHiddenUITestOnMacOSWithATimeLimit() throws {
        let arguments = [
            "submit", "--workspace", workspace, "--action", "test", "--platform", "macos", "--kind", "hidden-ui",
            "--test-timeout", "60",
        ]

        guard case .submit(_, let request) = try CommandParser.parse(arguments, now: Date()) else {
            Issue.record("Not a submit")
            return
        }
        #expect(request.kind == .hiddenUI)
    }

    @Test func refusesHiddenUIOnIOS() {
        #expect(throws: CommandLineError.self) {
            try CommandParser.parse(
                ["submit", "--workspace", workspace, "--action", "test", "--platform", "ios-sim", "--kind", "hidden-ui"],
                now: Date())
        }
    }
}
