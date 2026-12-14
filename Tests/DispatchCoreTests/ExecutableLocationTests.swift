import Foundation
import Testing

@testable import DispatchCore

struct ExecutableLocationTests {
    private func resolveSymlinks(_ path: String) -> String {
        let resolved = realpath(path, nil)!
        defer { free(resolved) }
        return String(cString: resolved)
    }

    @Test func returnsAnAbsoluteDirectoryWithoutSymlinks() throws {
        let directory = try ExecutableLocation.currentExecutableDirectory()

        #expect(directory.path.hasPrefix("/"))
        #expect(directory.path == resolveSymlinks(directory.path))
    }

    // Bundle.main.executablePath is the test host's own executable path; argv[0] may be a
    // relative or symlinked spelling of it, so the bundle path is the reliable reference.
    @Test func matchesTheResolvedDirectoryOfTheRunningExecutable() throws {
        let executablePath = try #require(Bundle.main.executablePath)
        let expectedDirectory = URL(filePath: resolveSymlinks(executablePath)).deletingLastPathComponent().path

        #expect(try ExecutableLocation.currentExecutableDirectory().path == expectedDirectory)
    }
}
