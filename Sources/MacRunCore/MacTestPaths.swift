import Foundation

public struct MacTestPaths: Sendable {
    public let root: URL

    public static let production = MacTestPaths(root: URL(filePath: "/Volumes/Build/mac-test"))

    public init(root: URL) {
        self.root = root
    }

    public var jobsDirectory: URL { root.appending(path: "jobs", directoryHint: .isDirectory) }
    public var sessionsDirectory: URL { root.appending(path: "sessions", directoryHint: .isDirectory) }
    public var workspacesDirectory: URL { root.appending(path: "workspaces", directoryHint: .isDirectory) }
    public var locksDirectory: URL { root.appending(path: "locks", directoryHint: .isDirectory) }
    public var xcodePackagesDirectory: URL { root.appending(path: "packages/xcode", directoryHint: .isDirectory) }
    public var swiftPMCacheDirectory: URL { root.appending(path: "packages/swiftpm", directoryHint: .isDirectory) }

    public func jobDirectory(id: String) -> URL {
        jobsDirectory.appending(path: id, directoryHint: .isDirectory)
    }

    public func sessionDirectory(id: String) -> URL {
        sessionsDirectory.appending(path: id, directoryHint: .isDirectory)
    }

    public func workspaceDirectory(id: String) -> URL {
        workspacesDirectory.appending(path: id, directoryHint: .isDirectory)
    }

    public func createDirectories() throws {
        let directories = [
            jobsDirectory, sessionsDirectory, workspacesDirectory, locksDirectory,
            xcodePackagesDirectory, swiftPMCacheDirectory,
        ]
        for directory in directories {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }
}
