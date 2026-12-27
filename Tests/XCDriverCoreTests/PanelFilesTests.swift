import Foundation
import Testing
import UniformTypeIdentifiers
@testable import XCDriverCore

struct PanelFilesTests {
    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "panel-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appending(path: "root/inner"), withIntermediateDirectories: true)
        return folder
    }

    @Test func countsAFileInTheFolderAsInside() throws {
        let folder = try makeFolder()
        let root = folder.appending(path: "root")
        #expect(PanelFiles.isInside(root.appending(path: "inner/a.txt"), folders: [root]))
        #expect(PanelFiles.isInside(root, folders: [root]))
    }

    @Test func refusesAPathThatLeavesTheFolder() throws {
        let folder = try makeFolder()
        let root = folder.appending(path: "root")
        #expect(!PanelFiles.isInside(root.appending(path: "inner/../../b.txt"), folders: [root]))
        #expect(!PanelFiles.isInside(folder.appending(path: "rootbeer"), folders: [root]))
    }

    @Test func refusesALinkThatLeadsOut() throws {
        let folder = try makeFolder()
        let root = folder.appending(path: "root")
        try FileManager.default.createSymbolicLink(at: root.appending(path: "Desktop"), withDestinationURL: folder)
        #expect(!PanelFiles.isInside(root.appending(path: "Desktop/b.txt"), folders: [root]))
    }

    @Test func mirrorsAnAbsolutePathUnderTheFolder() {
        let folder = URL(filePath: "/c/provided")
        #expect(PanelFiles.mirroredLocation(of: "/var/t/a.txt", under: folder)?.path == "/c/provided/var/t/a.txt")
        #expect(PanelFiles.mirroredLocation(of: "a.txt", under: folder) == nil)
        #expect(PanelFiles.mirroredLocation(of: "/var/../../a", under: folder) == nil)
        #expect(PanelFiles.mirroredLocation(of: "/", under: folder) == nil)
    }

    @Test func offersOnlyFilesOfTheAllowedTypes() {
        func isChoosable(_ type: UTType?, _ allowed: [UTType]) -> Bool {
            PanelFiles.isChoosable(isFolder: false, type: type, allowedTypes: allowed, canChooseFiles: true, canChooseFolders: false)
        }
        #expect(isChoosable(.png, [.image]))
        #expect(!isChoosable(.plainText, [.image]))
        #expect(!isChoosable(nil, [.image]))
        #expect(isChoosable(nil, []))
    }

    @Test func offersFoldersAndFilesAsThePanelSays() {
        func isChoosable(isFolder: Bool, files: Bool, folders: Bool) -> Bool {
            PanelFiles.isChoosable(isFolder: isFolder, type: .plainText, allowedTypes: [], canChooseFiles: files, canChooseFolders: folders)
        }
        #expect(isChoosable(isFolder: true, files: false, folders: true))
        #expect(!isChoosable(isFolder: true, files: true, folders: false))
        #expect(!isChoosable(isFolder: false, files: false, folders: true))
    }

    @Test func namesTheEntryOfTheFolderThatAPathLiesIn() throws {
        let folder = try makeFolder()
        #expect(PanelFiles.findEntryName(of: folder.appending(path: "root/inner"), in: folder) == "root")
        #expect(PanelFiles.findEntryName(of: folder, in: folder) == nil)
        #expect(PanelFiles.findEntryName(of: folder.appending(path: "root/../.."), in: folder) == nil)
    }

    @Test func takesOnlyWhatTheTestPutThereForItsOwn() throws {
        let folder = try makeFolder()
        let start = Date()
        func isOwn(_ path: String, testStart: Date) -> Bool {
            PanelFiles.isOwnTemporaryEntry(holding: folder.appending(path: path), in: folder, testStart: testStart)
        }
        // A copy of an old fixture keeps its creation date.
        try FileManager.default.setAttributes(
            [.creationDate: start - 100_000], ofItemAtPath: folder.appending(path: "root").path)
        try FileManager.default.createDirectory(at: folder.appending(path: "mn-b"), withIntermediateDirectories: true)

        #expect(isOwn("root/inner", testStart: start - 60))
        #expect(!isOwn("root/inner", testStart: start + 60))
        #expect(!isOwn("mn-b", testStart: start - 60))
    }
}
