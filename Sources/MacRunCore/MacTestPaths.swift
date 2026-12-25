import Foundation

public struct MacTestPaths: Sendable {
    public let root: URL

    /// Where macOS UI test products are copied to run, one folder per workspace id. It is on the internal disk,
    /// because a UI test runner built on the external volume asks for access to a removable volume and hangs.
    public let stageRoot: URL

    /// builder's temp folder, in which `TemporaryFolder` names the folders that mac-run's tools write to.
    public let userTemporaryDirectory: URL

    /// builder's home folder, in which `TestFileFolders` deletes what test processes leave.
    public let homeDirectory: URL

    /// Whether the root and stage are a development build's own. Simulators, caches and containers are still
    /// production's, so a command that touches them is refused.
    public let isDevelopmentRoot: Bool

    public static let production = MacTestPaths(
        root: URL(filePath: "/Volumes/Build/mac-test"),
        stageRoot: FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Caches/mac-node/stage", directoryHint: .isDirectory),
        userTemporaryDirectory: readUserTemporaryDirectory(),
        homeDirectory: FileManager.default.homeDirectoryForCurrentUser)

    /// Names, in a development build, a folder under builder's `mac-node-dev` that holds the whole mac-test root and
    /// stage, so that nothing it records is read by the installed mac-run.
    static let developmentRootVariable = "MACNODE_DEV_ROOT"

    /// The paths the running binary works on: the production ones, unless a development build is given its own root.
    static var current: MacTestPaths {
        #if DEBUG
            if let folder = ProcessInfo.processInfo.environment[developmentRootVariable] {
                return development(folder: folder)
            }
        #endif
        return production
    }

    #if DEBUG
        private static func development(folder: String) -> MacTestPaths {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let allowed = resolvingLinks(home.appending(path: "mac-node-dev", directoryHint: .isDirectory))
                .path(percentEncoded: false)
            let root = resolvingLinks(URL(filePath: folder, directoryHint: .isDirectory))
            precondition(
                root.path(percentEncoded: false).hasPrefix(allowed), "\(developmentRootVariable) must be a folder under \(allowed)")
            return MacTestPaths(
                root: root.appending(path: "mac-test", directoryHint: .isDirectory),
                stageRoot: root.appending(path: "stage", directoryHint: .isDirectory),
                userTemporaryDirectory: production.userTemporaryDirectory, homeDirectory: home, isDevelopmentRoot: true)
        }

        /// `url` with every link in it resolved, also when its last folders do not exist yet.
        static func resolvingLinks(_ url: URL) -> URL {
            let standard = url.standardizedFileURL
            if let real = realpath(standard.path(percentEncoded: false), nil) {
                defer { free(real) }
                return URL(filePath: String(cString: real), directoryHint: .isDirectory)
            }
            guard standard.pathComponents.count > 1 else { return standard }
            return resolvingLinks(standard.deletingLastPathComponent())
                .appending(path: standard.lastPathComponent, directoryHint: .isDirectory)
        }
    #endif

    /// Not `FileManager.temporaryDirectory`, which `TMPDIR` overrides.
    private static func readUserTemporaryDirectory() -> URL {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &path, path.count)
        precondition(length > 0 && length <= path.count, "macOS names no user temp folder")
        return path.withUnsafeBufferPointer { URL(filePath: String(cString: $0.baseAddress!), directoryHint: .isDirectory) }
    }

    /// The folder of the stage root that holds one folder per UI session. It is not a workspace stage, and
    /// its name is not a workspace id.
    public static let sessionStagesFolderName = "sessions"

    public init(
        root: URL, stageRoot: URL, userTemporaryDirectory: URL, homeDirectory: URL, isDevelopmentRoot: Bool = false
    ) {
        self.root = root
        self.stageRoot = stageRoot
        self.userTemporaryDirectory = userTemporaryDirectory
        self.homeDirectory = homeDirectory
        self.isDevelopmentRoot = isDevelopmentRoot
    }

    public var jobsDirectory: URL { root.appending(path: "jobs", directoryHint: .isDirectory) }
    public var sessionsDirectory: URL { root.appending(path: "sessions", directoryHint: .isDirectory) }
    public var workspacesDirectory: URL { root.appending(path: "workspaces", directoryHint: .isDirectory) }
    public var locksDirectory: URL { root.appending(path: "locks", directoryHint: .isDirectory) }
    public var xcodePackagesDirectory: URL { root.appending(path: "packages/xcode", directoryHint: .isDirectory) }
    public var swiftPMCacheDirectory: URL { root.appending(path: "packages/swiftpm", directoryHint: .isDirectory) }

    public var gcLogFile: URL { root.appending(path: "gc.log") }
    public var gcLockFile: URL { locksDirectory.appending(path: "gc.lock") }
    /// While this file exists the Mac is draining: no new jobs or sessions start.
    public var drainFile: URL { root.appending(path: "drain") }

    public func jobDirectory(id: String) -> URL {
        jobsDirectory.appending(path: id, directoryHint: .isDirectory)
    }

    public func sessionDirectory(id: String) -> URL {
        sessionsDirectory.appending(path: id, directoryHint: .isDirectory)
    }

    /// Where the files of a session that `macui` or the app touch live, on the internal disk.
    public func sessionStageDirectory(id: String) -> URL {
        stageRoot.appending(path: Self.sessionStageRelativePath(id: id), directoryHint: .isDirectory)
    }

    /// The session's stage folder relative to `stageRoot`, the form `ConfinedDeletion` takes.
    public static func sessionStageRelativePath(id: String) -> String {
        "\(sessionStagesFolderName)/\(id)"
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
