import Foundation
import Testing

@testable import MacRunCore

@Suite struct TemporaryFolderTests {
    @Test func refusesToEmptyALinkedFolderAndLeavesWhatItPointsTo() throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let userTemporaryDirectory = base.appending(path: "user-temp", directoryHint: .isDirectory)
        let target = base.appending(path: "home", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: userTemporaryDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data().write(to: target.appending(path: "keep"))
        try FileManager.default.createSymbolicLink(
            at: userTemporaryDirectory.appending(path: TemporaryFolder.desktop.rawValue), withDestinationURL: target)

        #expect(throws: ConfinedDeletionError.self) { try TemporaryFolder.desktop.empty(in: userTemporaryDirectory) }

        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path) == ["keep"])
    }
}
