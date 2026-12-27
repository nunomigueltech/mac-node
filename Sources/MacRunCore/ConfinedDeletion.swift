import Foundation

public enum ConfinedDeletionError: Error, Equatable, CustomStringConvertible {
    case refusedPath(path: String, reason: String)
    case systemCall(operation: String, path: String, code: Int32)

    /// A file's name is in the path and may hold any character, so it must not start a log line of its own.
    public var description: String {
        switch self {
        case .refusedPath(let path, let reason):
            "Refusing to touch '\(Self.escapeControlCharacters(path))': \(reason)"
        case .systemCall(let operation, let path, let code):
            "\(operation) failed for '\(Self.escapeControlCharacters(path))': \(String(cString: strerror(code)))"
        }
    }

    private static func escapeControlCharacters(_ text: String) -> String {
        let escapedCharacters = CharacterSet.controlCharacters.union(.newlines)
        return text.unicodeScalars
            .map { escapedCharacters.contains($0) ? $0.escaped(asASCII: true) : String($0) }
            .joined()
    }
}

/// The only code that deletes what gc, stage eviction, `TemporaryFolder` and `TestFileFolders` remove: under the
/// mac-test root, the stage root, the temp folders mac-run gives its tools and the test file folders.
/// The two fixed files `drain` and `.doctor-probe` are removed directly by `drain --resume` and by doctor.
///
/// A target is a path relative to the root. Every parent component is opened with `O_NOFOLLOW` from a
/// descriptor of the root, so a symbolic link anywhere on the way is refused and nothing behind it is touched.
/// Deleting means renaming into `<root>/.trash`, which moves a symbolic link itself and never what it points to;
/// `emptyTrash` then unlinks the trash entries one descriptor-relative step at a time without following links.
public struct ConfinedDeletion: Sendable {
    public enum MoveOutcome: Equatable, Sendable {
        case moved
        case alreadyGone
    }

    static let trashName = ".trash"
    private static let trashPermissions: mode_t = 0o700
    private static let allocationBlockBytes = 512
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    /// Resolved once with `realpath`, so links in it are followed.
    private let basePath: String
    /// The folders from `basePath` down to the root, opened without following links.
    private var rootComponents: [String] = []
    /// Never touched, at any depth.
    private let untouchableTopLevelNames: Set<String>
    /// Folders that must exist; only what is inside them may be deleted.
    private let protectedFolderNames: Set<String>

    /// The mac-test root, with its `ci`, job, session, workspace, lock and package folders protected.
    public static func macTestRoot(_ root: URL) throws -> ConfinedDeletion {
        try ConfinedDeletion(
            base: root, untouchableTopLevelNames: ["ci", trashName],
            protectedFolderNames: ["jobs", "sessions", "workspaces", "locks", "packages"])
    }

    /// A root where only the trash is off limits and no folder is protected, such as the stage root, whose
    /// entries are the workspace folders themselves. The root is resolved once, so a link in the root's own path
    /// is followed here and nowhere else.
    public init(root: URL) throws {
        try self.init(base: root, untouchableTopLevelNames: [Self.trashName], protectedFolderNames: [])
    }

    /// Like `init(root:)` for a root that whoever writes below `base` could replace with a link: only `base` is
    /// resolved, and a symbolic link between it and the root is refused whenever the root is opened.
    init(folder: String, below base: URL) throws {
        try self.init(root: base)
        rootComponents = try splitIntoSafeComponents(folder)
    }

    private init(base: URL, untouchableTopLevelNames: Set<String>, protectedFolderNames: Set<String>) throws {
        guard let resolvedPath = realpath(base.path, nil) else {
            throw ConfinedDeletionError.systemCall(operation: "realpath", path: base.path, code: errno)
        }
        defer { free(resolvedPath) }
        basePath = String(cString: resolvedPath)
        self.untouchableTopLevelNames = untouchableTopLevelNames
        self.protectedFolderNames = protectedFolderNames
    }

    /// Renames the target into the trash under a unique name. A target that does not exist, or whose parent
    /// folder does not exist, is already gone.
    public func moveToTrash(_ relativePath: String) throws -> MoveOutcome {
        let components = try validatedComponents(of: relativePath)
        guard let parent = try openParentDirectory(of: components, relativePath: relativePath) else {
            return .alreadyGone
        }
        defer { close(parent) }
        let trash = try openTrash()
        defer { close(trash) }

        let name = components[components.count - 1]
        guard renameat(parent, name, trash, "\(UUID().uuidString)-\(name)") == 0 else {
            let code = errno
            switch code {
            case ENOENT: return .alreadyGone
            case EXDEV: throw refused(relativePath, "it is on another volume than the trash")
            default: throw systemCall("renameat", relativePath, code)
            }
        }
        return .moved
    }

    /// Unlinks everything in the trash. Keeps going after a failure and reports the first one at the end.
    public func emptyTrash() throws {
        let trash = try openTrash()
        defer { close(trash) }
        try removeEntries(inDirectory: trash, path: Self.trashName)
    }

    /// Deletes these direct entries of the root, keeping going after a failure and reporting the first one at
    /// the end.
    public func delete(rootEntries names: [String]) throws {
        var firstError: Error?
        for name in names {
            do {
                _ = try moveToTrash(name)
            } catch {
                firstError = firstError ?? error
            }
        }
        try emptyTrash()
        if let firstError { throw firstError }
    }

    /// Deletes everything in the root except its trash folder, which stays, empty.
    public func deleteContentsOfRoot() throws {
        let root = try openRoot()
        defer { close(root) }
        try delete(rootEntries: try listEntryNames(inDirectory: root, path: rootPath).filter { $0 != Self.trashName })
    }

    /// Bytes allocated on disk by the target and everything below it, links counted as links.
    /// Zero when the target does not exist.
    public func allocatedSize(of relativePath: String) throws -> Int {
        let components = try validatedComponents(of: relativePath)
        guard let parent = try openParentDirectory(of: components, relativePath: relativePath) else { return 0 }
        defer { close(parent) }
        return try allocatedBytes(ofEntry: components[components.count - 1], in: parent, path: relativePath)
    }

    /// The direct entries of a folder below the root and when each was last modified, without the trash that a
    /// deletion confined to the folder leaves in it. A folder that does not exist has none; a symbolic link on
    /// the way, or as the folder itself, is refused.
    public func entries(in relativePath: String) throws -> [(name: String, modifiedAt: Date)] {
        let components = try validatedComponents(of: relativePath)
        guard let directory = try openDirectory(components, relativePath: relativePath) else { return [] }
        defer { close(directory) }
        return try listEntryNames(inDirectory: directory, path: relativePath)
            .filter { $0 != Self.trashName }
            .compactMap { name in
                let entryPath = "\(relativePath)/\(name)"
                guard let status = try readEntryStatus(named: name, in: directory, path: entryPath) else { return nil }
                return (name, Date(timeIntervalSince1970: TimeInterval(status.st_mtimespec.tv_sec)))
            }
    }

    // MARK: Validation

    private func validatedComponents(of relativePath: String) throws -> [String] {
        let components = try splitIntoSafeComponents(relativePath)
        guard !untouchableTopLevelNames.contains(components[0]) else {
            throw refused(relativePath, "'\(components[0])' is never touched")
        }
        guard components.count > 1 || !protectedFolderNames.contains(components[0]) else {
            throw refused(relativePath, "'\(components[0])' is a protected folder")
        }
        return components
    }

    private func splitIntoSafeComponents(_ relativePath: String) throws -> [String] {
        guard !relativePath.isEmpty else { throw refused(relativePath, "the path is empty") }
        guard !relativePath.hasPrefix("/") else { throw refused(relativePath, "the path is absolute") }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let hasUnsafeComponent = components.contains { $0.isEmpty || $0 == "." || $0 == ".." }
        guard !hasUnsafeComponent else {
            throw refused(relativePath, "the path has an empty, '.' or '..' component")
        }
        return components
    }

    // MARK: Walking

    private var rootPath: String {
        ([basePath] + rootComponents).joined(separator: "/")
    }

    private func openRoot() throws -> Int32 {
        let base = open(basePath, Self.directoryFlags)
        guard base >= 0 else { throw systemCall("open", basePath, errno) }
        guard let root = try openDirectory(rootComponents, below: base, path: rootPath) else {
            throw systemCall("openat", rootPath, ENOENT)
        }
        return root
    }

    /// The directory that holds the target, or nil when a folder on the way does not exist.
    private func openParentDirectory(of components: [String], relativePath: String) throws -> Int32? {
        try openDirectory(components.dropLast(), relativePath: relativePath)
    }

    /// Nil when the folder, or one on the way, does not exist.
    private func openDirectory(_ components: some Sequence<String>, relativePath: String) throws -> Int32? {
        try openDirectory(components, below: try openRoot(), path: relativePath)
    }

    /// Walks down from `start`, which it closes, without following links. Nil when a folder does not exist.
    private func openDirectory(_ components: some Sequence<String>, below start: Int32, path: String) throws -> Int32? {
        var current = start
        for name in components {
            let next = openat(current, name, Self.directoryFlags)
            let code = errno
            close(current)
            guard next >= 0 else {
                switch code {
                case ENOENT: return nil
                case ELOOP, ENOTDIR: throw refused(path, "'\(name)' is a symbolic link or not a directory")
                default: throw systemCall("openat", path, code)
                }
            }
            current = next
        }
        return current
    }

    private func openTrash() throws -> Int32 {
        let root = try openRoot()
        defer { close(root) }
        if mkdirat(root, Self.trashName, Self.trashPermissions) != 0 && errno != EEXIST {
            throw systemCall("mkdirat", Self.trashName, errno)
        }
        let trash = openat(root, Self.trashName, Self.directoryFlags)
        guard trash >= 0 else { throw systemCall("openat", Self.trashName, errno) }
        return trash
    }

    private func withSubdirectory<Result>(
        named name: String, in directory: Int32, path: String, _ body: (Int32) throws -> Result
    ) throws -> Result {
        let descriptor = openat(directory, name, Self.directoryFlags)
        guard descriptor >= 0 else { throw systemCall("openat", path, errno) }
        defer { close(descriptor) }
        return try body(descriptor)
    }

    private func listEntryNames(inDirectory directory: Int32, path: String) throws -> [String] {
        let duplicate = dup(directory)
        guard duplicate >= 0 else { throw systemCall("dup", path, errno) }
        guard let stream = fdopendir(duplicate) else {
            let code = errno
            close(duplicate)
            throw systemCall("fdopendir", path, code)
        }
        defer { closedir(stream) }

        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { namePointer in
                namePointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }

    private func readEntryStatus(named name: String, in directory: Int32, path: String) throws -> stat? {
        var status = stat()
        guard fstatat(directory, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw systemCall("fstatat", path, errno)
        }
        return status
    }

    private func isDirectory(_ status: stat) -> Bool {
        status.st_mode & S_IFMT == S_IFDIR
    }

    // MARK: Emptying and measuring

    private func removeEntries(inDirectory directory: Int32, path: String) throws {
        var firstError: Error?
        for name in try listEntryNames(inDirectory: directory, path: path) {
            do {
                try removeEntry(named: name, in: directory, path: "\(path)/\(name)")
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
    }

    private func removeEntry(named name: String, in directory: Int32, path: String) throws {
        guard let status = try readEntryStatus(named: name, in: directory, path: path) else { return }
        guard isDirectory(status) else {
            guard unlinkat(directory, name, 0) == 0 else { throw systemCall("unlinkat", path, errno) }
            return
        }
        try withSubdirectory(named: name, in: directory, path: path) { child in
            try removeEntries(inDirectory: child, path: path)
        }
        guard unlinkat(directory, name, AT_REMOVEDIR) == 0 else { throw systemCall("unlinkat", path, errno) }
    }

    private func allocatedBytes(ofEntry name: String, in directory: Int32, path: String) throws -> Int {
        guard let status = try readEntryStatus(named: name, in: directory, path: path) else { return 0 }
        let ownBytes = Int(status.st_blocks) * Self.allocationBlockBytes
        guard isDirectory(status) else { return ownBytes }
        do {
            return try withSubdirectory(named: name, in: directory, path: path) { child in
                var total = ownBytes
                for entryName in try listEntryNames(inDirectory: child, path: path) {
                    total += try allocatedBytes(ofEntry: entryName, in: child, path: "\(path)/\(entryName)")
                }
                return total
            }
        } catch ConfinedDeletionError.systemCall(_, _, ENOENT) {
            return ownBytes  // The folder vanished while it was measured.
        }
    }

    // MARK: Errors

    private func refused(_ path: String, _ reason: String) -> ConfinedDeletionError {
        .refusedPath(path: path, reason: reason)
    }

    private func systemCall(_ operation: String, _ path: String, _ code: Int32) -> ConfinedDeletionError {
        .systemCall(operation: operation, path: path, code: code)
    }
}
