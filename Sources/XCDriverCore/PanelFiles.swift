import Foundation
import UniformTypeIdentifiers

/// The rules for the files that a stand-in for an open or save panel deals with.
public enum PanelFiles {
    /// The folders in the temporary folder of a copy's container that hold the files of its save and open panels.
    public static let savedFolderName = "harness-saved"
    public static let providedFolderName = "harness-provided"

    /// Whether `url` leads to one of `folders` or into it. Symbolic links are followed first, so that a link in a
    /// container to the user's Desktop does not count as inside it.
    public static func isInside(_ url: URL, folders: [URL]) -> Bool {
        guard let path = resolve(url) else { return false }
        return folders.contains { folder in resolve(folder).map(path.starts(with:)) == true }
    }

    /// The name of the entry of `folder` that `url` is or lies in, symbolic links followed; nil outside it.
    public static func findEntryName(of url: URL, in folder: URL) -> String? {
        guard let path = resolve(url), let base = resolve(folder), path.count > base.count, path.starts(with: base)
        else { return nil }
        return path[base.count]
    }

    /// Whether the entry of the shared temporary folder that holds `url` is a test's own: put there since the test
    /// began, and not one that mac-node keeps there for its jobs. A copy of an old file keeps the old file's
    /// creation date, so the date it was added to the folder counts.
    public static func isOwnTemporaryEntry(holding url: URL, in temporaryFolder: URL, testStart: Date) -> Bool {
        guard let name = findEntryName(of: url, in: temporaryFolder), !name.hasPrefix("mn-") else { return false }
        let entry = temporaryFolder.appending(path: name)
        guard let added = try? entry.resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate else {
            return false
        }
        return added >= testStart
    }

    /// The path's components with every link followed, also a link ahead of a part that does not exist yet. Nil for
    /// a link that leads nowhere.
    private static func resolve(_ url: URL) -> [String]? {
        if let real = realpath(url.path, nil) {
            defer { free(real) }
            return URL(filePath: String(cString: real)).pathComponents
        }
        var status = stat()
        guard lstat(url.path, &status) != 0, url.pathComponents.count > 1, url.lastPathComponent != ".." else { return nil }
        return resolve(url.deletingLastPathComponent()).map { $0 + [url.lastPathComponent] }
    }

    /// Where a copy of the file that a test names as `path` lies under `folder`. Nil for a path that is not absolute
    /// or that would lead out of `folder`.
    public static func mirroredLocation(of path: String, under folder: URL) -> URL? {
        let components = URL(filePath: path).pathComponents
        guard path.hasPrefix("/"), components.count > 1, !components.contains("..") else { return nil }
        return components.dropFirst().reduce(folder) { $0.appending(path: $1) }
    }

    /// Whether an open panel lets this entry be chosen, its delegate aside. A package counts as a file.
    public static func isChoosable(
        isFolder: Bool, type: UTType?, allowedTypes: [UTType], canChooseFiles: Bool, canChooseFolders: Bool
    ) -> Bool {
        if isFolder { return canChooseFolders }
        guard canChooseFiles else { return false }
        return allowedTypes.isEmpty || type.map { type in allowedTypes.contains { type.conforms(to: $0) } } == true
    }
}
