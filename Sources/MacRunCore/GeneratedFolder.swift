import Foundation

/// A folder of the mac-test root whose content mac-run generates, kept up to date without touching unchanged files,
/// so that the next build compiles only what changed.
enum GeneratedFolder {
    /// Makes `directory` hold exactly `files`, named by their paths relative to it. Other files go to the trash of
    /// `root`, which `directory` is inside.
    static func write(_ files: [String: Data], into directory: URL, under root: URL) throws {
        let fileManager = FileManager.default
        let relativeDirectory = String(directory.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
        let deletion = try ConfinedDeletion.macTestRoot(root)
        let existing = fileManager.enumerator(atPath: directory.path)?.compactMap { $0 as? String } ?? []
        for path in existing where files[path] == nil {
            var isDirectory: ObjCBool = false
            let isThere = fileManager.fileExists(atPath: directory.appending(path: path).path, isDirectory: &isDirectory)
            guard isThere, !isDirectory.boolValue else { continue }
            _ = try deletion.moveToTrash("\(relativeDirectory)/\(path)")
        }
        for (path, content) in files {
            let file = directory.appending(path: path)
            guard (try? Data(contentsOf: file)) != content else { continue }
            try fileManager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: file)
        }
    }
}
