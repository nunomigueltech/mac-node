import Foundation
import Testing

@testable import MacRunCore

/// A mac-test root with the protected folders, each holding a marker file, and a separate folder outside it.
private struct DeletionFixture {
    static let protectedFolders = ["jobs", "sessions", "workspaces", "locks", "packages", "ci"]

    let root: URL
    let outside: URL
    let deletion: ConfinedDeletion

    init() throws {
        let base = try makeTemporaryDirectory()
        root = base.appending(path: "root", directoryHint: .isDirectory)
        outside = base.appending(path: "outside", directoryHint: .isDirectory)
        for folder in Self.protectedFolders {
            try Self.write("marker", to: root.appending(path: "\(folder)/marker.txt"))
        }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "secret".write(to: outside.appending(path: "secret.txt"), atomically: true, encoding: .utf8)
        deletion = try ConfinedDeletion.macTestRoot(root)
    }

    func write(_ text: String, to relativePath: String) throws {
        try Self.write(text, to: root.appending(path: relativePath))
    }

    private static func write(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    func link(_ relativePath: String, to destination: URL) throws {
        let linkURL = root.appending(path: relativePath)
        try FileManager.default.createDirectory(
            at: linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: destination.path)
    }

    func exists(_ relativePath: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: root.appending(path: relativePath).path)) != nil
    }

    var outsideSecretSurvives: Bool {
        (try? String(contentsOf: outside.appending(path: "secret.txt"), encoding: .utf8)) == "secret"
    }

    var trashEntries: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: ".trash").path)) ?? []
    }

    func remove() {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }
}

@Suite struct ConfinedDeletionTests {
    @Test(arguments: [
        "", "/etc/passwd", "/", ".", "..", "workspaces/..", "workspaces/../jobs", "workspaces//x", "workspaces/",
        "workspaces/./x", ".trash", ".trash/entry", "jobs", "sessions", "workspaces", "locks", "packages", "ci", "ci/a",
        "ci/a/b",
    ])
    func refusesPathsThatLeaveTheDeletableArea(path: String) throws {
        let fixture = try DeletionFixture()
        defer { fixture.remove() }

        #expect(throws: ConfinedDeletionError.self) { try fixture.deletion.moveToTrash(path) }

        for folder in DeletionFixture.protectedFolders {
            #expect(fixture.exists("\(folder)/marker.txt"))
        }
    }

    @Test func refusalMessageNamesThePathAndTheReason() throws {
        let fixture = try DeletionFixture()
        defer { fixture.remove() }

        let error = #expect(throws: ConfinedDeletionError.self) { try fixture.deletion.moveToTrash("workspaces/../jobs") }

        #expect(error?.description.contains("workspaces/../jobs") == true)
        #expect(error?.description.contains("'..'") == true)
    }

    @Test func movesAFolderIntoTheTrashWithItsContents() throws {
        let fixture = try DeletionFixture()
        defer { fixture.remove() }
        try fixture.write("data", to: "workspaces/w1/DerivedData/Build/file.o")

        let outcome = try fixture.deletion.moveToTrash("workspaces/w1")

        #expect(outcome == .moved)
        #expect(!fixture.exists("workspaces/w1"))
        #expect(fixture.exists("workspaces"))
        #expect(fixture.trashEntries.count == 1)
        #expect(fixture.trashEntries[0].hasSuffix("-w1"))
    }

    @Test(arguments: [
        ConfinedDeletionError.refusedPath(path: "a\nb\r\u{1B}c\u{2028}d", reason: "no"),
        .systemCall(operation: "unlinkat", path: "a\nb\r\u{1B}c\u{2028}d", code: ENOENT),
    ])
    func describesAPathWithoutItsNewlinesAndControlCharacters(error: ConfinedDeletionError) {
        #expect(error.description.contains(#"'a\nb\r\u{1B}c\u{2028}d'"#))
    }

    @Test func missingTargetIsAlreadyGone() throws {
        let fixture = try DeletionFixture()
        defer { fixture.remove() }

        #expect(try fixture.deletion.moveToTrash("workspaces/never-existed") == .alreadyGone)
        #expect(try fixture.deletion.moveToTrash("workspaces/never-existed/results/x") == .alreadyGone)
        #expect(fixture.trashEntries.isEmpty)
    }

    @Test func refusesASymbolicLinkAsParentComponentAndTouchesNothingBehindIt() throws {
        let fixture = try DeletionFixture()
        defer { fixture.remove() }
        try fixture.link("workspaces/linked", to: fixture.outside)

        #expect(throws: ConfinedDeletionError.self) { try fixture.deletion.moveToTrash("workspaces/linked/secret.txt") }

        #expect(fixture.outsideSecretSurvives)
        #expect(fixture.exists("workspaces/linked"))
    }

    @Test func refusesASymbolicLinkInTheMiddleOfAMeasuredPath() throws {
        let fixture = try DeletionFixture()
        defer { fixture.remove() }
        try fixture.link("workspaces/linked", to: fixture.outside)

        #expect(throws: ConfinedDeletionError.self) { try fixture.deletion.allocatedSize(of: "workspaces/linked/secret.txt") }
    }

    @Test func movesASymbolicLinkAsTargetWithoutTouchingWhatItPointsTo() throws {
        let fixture = try DeletionFixture()
        defer { fixture.remove() }
        try fixture.link("workspaces/linked", to: fixture.outside)

        #expect(try fixture.deletion.moveToTrash("workspaces/linked") == .moved)
        try fixture.deletion.emptyTrash()

        #expect(!fixture.exists("workspaces/linked"))
        #expect(fixture.outsideSecretSurvives)
        #expect(fixture.trashEntries.isEmpty)
    }

    @Test func unlinksSymbolicLinksInsideADeletedFolderWithoutFollowingThem() throws {
        let fixture = try DeletionFixture()
        defer { fixture.remove() }
        try fixture.write("data", to: "workspaces/w1/src/file.swift")
        try fixture.link("workspaces/w1/src/outside-link", to: fixture.outside)
        try fixture.link("workspaces/w1/outside-file-link", to: fixture.outside.appending(path: "secret.txt"))

        _ = try fixture.deletion.moveToTrash("workspaces/w1")
        try fixture.deletion.emptyTrash()

        #expect(!fixture.exists("workspaces/w1"))
        #expect(fixture.trashEntries.isEmpty)
        #expect(fixture.outsideSecretSurvives)
    }

    @Test func emptiesTrashEntriesLeftOverByAnEarlierRun() throws {
        let fixture = try DeletionFixture()
        defer { fixture.remove() }
        try fixture.write("old", to: ".trash/leftover/deep/er/file.txt")
        try fixture.write("old", to: ".trash/loose-file")
        try fixture.link(".trash/leftover/link", to: fixture.outside)

        try fixture.deletion.emptyTrash()

        #expect(fixture.exists(".trash"))
        #expect(fixture.trashEntries.isEmpty)
        #expect(fixture.outsideSecretSurvives)
    }

    @Test func emptyTrashCreatesTheTrashWhenItIsMissing() throws {
        let fixture = try DeletionFixture()
        defer { fixture.remove() }

        try fixture.deletion.emptyTrash()

        #expect(fixture.exists(".trash"))
    }

    @Test func measuresAllocatedSizeOfFilesAndFoldersWithoutFollowingLinks() throws {
        let fixture = try DeletionFixture()
        defer { fixture.remove() }
        try fixture.write(String(repeating: "x", count: 100_000), to: "workspaces/w1/big.bin")
        try fixture.link("workspaces/w1/link-to-outside", to: fixture.outside)

        let folderSize = try fixture.deletion.allocatedSize(of: "workspaces/w1")
        let fileSize = try fixture.deletion.allocatedSize(of: "workspaces/w1/big.bin")

        #expect(fileSize >= 100_000)
        #expect(folderSize >= fileSize)
        #expect(folderSize < fileSize + 100_000)
        #expect(try fixture.deletion.allocatedSize(of: "workspaces/missing") == 0)
    }

    @Test func rejectsARootThatDoesNotExist() throws {
        let missing = URL(filePath: "/nonexistent-mac-test-root-\(UUID().uuidString)")

        #expect(throws: ConfinedDeletionError.self) { try ConfinedDeletion.macTestRoot(missing) }
    }

    // MARK: Stage root

    @Test(arguments: [".trash", ".trash/entry", "..", "a/../b", "/etc/passwd", ""])
    func stageRootRefusesPathsThatLeaveTheDeletableArea(path: String) throws {
        let fixture = try StageFixture()
        defer { fixture.remove() }

        #expect(throws: ConfinedDeletionError.self) { try fixture.deletion.moveToTrash(path) }
        #expect(fixture.exists("w1/file"))
    }

    @Test func stageRootRefusesASymbolicLinkAsParentComponent() throws {
        let fixture = try StageFixture()
        defer { fixture.remove() }
        try FileManager.default.createSymbolicLink(
            atPath: fixture.root.appending(path: "link").path, withDestinationPath: fixture.outside.path)

        #expect(throws: ConfinedDeletionError.self) { try fixture.deletion.moveToTrash("link/secret.txt") }
        #expect(FileManager.default.fileExists(atPath: fixture.outside.appending(path: "secret.txt").path))
    }

    @Test func stageRootDeletesAWorkspaceFolderAndEmptiesTheTrash() throws {
        let fixture = try StageFixture()
        defer { fixture.remove() }

        #expect(try fixture.deletion.moveToTrash("w1") == .moved)
        try fixture.deletion.emptyTrash()

        #expect(!fixture.exists("w1"))
        #expect(fixture.exists("w2/file"))
        #expect((try? FileManager.default.contentsOfDirectory(atPath: fixture.root.appending(path: ".trash").path)) == [])
    }

    @Test func stageRootHasNoProtectedFolders() throws {
        let fixture = try StageFixture()
        defer { fixture.remove() }

        // "jobs" is protected under the mac-test root but is just a name here.
        try Data().write(to: fixture.root.appending(path: "jobs"))
        #expect(try fixture.deletion.moveToTrash("jobs") == .moved)
    }
}

private struct StageFixture {
    let root: URL
    let outside: URL
    let deletion: ConfinedDeletion

    init() throws {
        let base = try makeTemporaryDirectory()
        root = base.appending(path: "stage", directoryHint: .isDirectory)
        outside = base.appending(path: "outside", directoryHint: .isDirectory)
        for folder in ["w1", "w2"] {
            try FileManager.default.createDirectory(
                at: root.appending(path: folder, directoryHint: .isDirectory), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: root.appending(path: "\(folder)/file"))
        }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outside.appending(path: "secret.txt"))
        deletion = try ConfinedDeletion(root: root)
    }

    func exists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appending(path: relativePath).path)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }
}
