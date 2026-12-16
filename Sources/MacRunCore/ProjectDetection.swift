import Foundation

public enum XcodeContainer: Equatable, Sendable {
    case workspace(URL)
    case project(URL)

    public var url: URL {
        switch self {
        case .workspace(let url), .project(let url): return url
        }
    }

    public var name: String { url.deletingPathExtension().lastPathComponent }

    public var xcodebuildArguments: [String] {
        switch self {
        case .workspace(let url): return ["-workspace", url.path(percentEncoded: false)]
        case .project(let url): return ["-project", url.path(percentEncoded: false)]
        }
    }
}

public enum ProjectDetectionError: Error, Equatable, CustomStringConvertible {
    case noContainer(searchedDirectory: String)
    case ambiguousContainers([String])
    case missingPackageManifest(directory: String)
    case schemeNotFound(requested: String, available: [String])
    case ambiguousSchemes([String])

    public var description: String {
        switch self {
        case .noContainer(let searchedDirectory):
            return "No .xcworkspace or .xcodeproj found in \(searchedDirectory) or its subdirectories (up to 2 levels deep). "
                + "Use --subdir to point at the app directory, or --workspace-file / --project to name the container."
        case .ambiguousContainers(let paths):
            return "Several Xcode containers found: \(paths.joined(separator: ", ")). "
                + "Choose one with --workspace-file or --project."
        case .missingPackageManifest(let directory):
            return "No Package.swift in \(directory). Use --subdir to point at the Swift package directory."
        case .schemeNotFound(let requested, let available):
            return "Scheme \"\(requested)\" not found. Available schemes: \(available.joined(separator: ", "))"
        case .ambiguousSchemes(let schemes):
            return "Several schemes available: \(schemes.joined(separator: ", ")). Choose one with --scheme."
        }
    }
}

public enum ProjectDetection {
    private static let maximumSearchDepth = 2
    private static let skippedDirectoryNames: Set<String> = [
        "DerivedData", "Pods", "node_modules",
    ]

    public static func findXcodeContainer(in directory: URL) throws -> XcodeContainer {
        for depth in 0...maximumSearchDepth {
            let candidates = containers(in: directory, atDepth: depth)
            let workspaces = candidates.filter { if case .workspace = $0.container { true } else { false } }
            let preferred = workspaces.isEmpty ? candidates : workspaces

            if preferred.count == 1 { return preferred[0].container }
            if preferred.count > 1 {
                throw ProjectDetectionError.ambiguousContainers(preferred.map(\.relativePath).sorted())
            }
        }
        throw ProjectDetectionError.noContainer(searchedDirectory: directory.path(percentEncoded: false))
    }

    public static func requirePackageManifest(in directory: URL) throws {
        let manifest = directory.appending(path: "Package.swift")
        guard FileManager.default.fileExists(atPath: manifest.path(percentEncoded: false)) else {
            throw ProjectDetectionError.missingPackageManifest(directory: directory.path(percentEncoded: false))
        }
    }

    /// `-list` resolves packages; pointing it at the shared packages folder keeps the checkouts out of
    /// ~/Library. xcodebuild refuses `-derivedDataPath` with `-list` unless a scheme is given.
    public static func listArguments(container: XcodeContainer, packagesDirectory: URL) -> [String] {
        ["-list", "-json"] + container.xcodebuildArguments + [
            "-clonedSourcePackagesDirPath", packagesDirectory.path(percentEncoded: false),
        ]
    }

    public static func chooseScheme(listOutput: Data, container: XcodeContainer, requested: String?) throws -> String {
        let schemes = try parseSchemes(listOutput)

        if let requested {
            guard schemes.contains(requested) else {
                throw ProjectDetectionError.schemeNotFound(requested: requested, available: schemes)
            }
            return requested
        }
        if schemes.contains(container.name) { return container.name }
        if schemes.count == 1 { return schemes[0] }
        throw ProjectDetectionError.ambiguousSchemes(schemes)
    }

    // MARK: - Container search

    private struct FoundContainer {
        let container: XcodeContainer
        let relativePath: String
    }

    private struct SearchedDirectory {
        let url: URL
        let relativePath: String

        func appendingRelativePath(of child: URL) -> String {
            relativePath.isEmpty ? child.lastPathComponent : "\(relativePath)/\(child.lastPathComponent)"
        }
    }

    private static func containers(in directory: URL, atDepth depth: Int) -> [FoundContainer] {
        directoriesToSearch(from: directory, atDepth: depth).flatMap { searched in
            childDirectories(of: searched.url).compactMap { child in
                container(for: child).map {
                    FoundContainer(container: $0, relativePath: searched.appendingRelativePath(of: child))
                }
            }
        }
    }

    private static func directoriesToSearch(from directory: URL, atDepth depth: Int) -> [SearchedDirectory] {
        var level = [SearchedDirectory(url: directory, relativePath: "")]
        for _ in 0..<depth {
            level = level.flatMap { searched in
                childDirectories(of: searched.url).filter(isSearchable).map {
                    SearchedDirectory(url: $0, relativePath: searched.appendingRelativePath(of: $0))
                }
            }
        }
        return level
    }

    private static func childDirectories(of directory: URL) -> [URL] {
        let children = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey])
        return (children ?? []).filter(isDirectory)
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    private static func container(for url: URL) -> XcodeContainer? {
        // Directory listings return URLs with a trailing slash; xcodebuild arguments should not have one.
        let pathWithoutTrailingSlash = URL(filePath: url.path(percentEncoded: false), directoryHint: .notDirectory)
        switch url.pathExtension {
        case "xcworkspace": return .workspace(pathWithoutTrailingSlash)
        case "xcodeproj": return .project(pathWithoutTrailingSlash)
        default: return nil
        }
    }

    private static func isSearchable(_ directory: URL) -> Bool {
        let name = directory.lastPathComponent
        if name.hasPrefix(".") || skippedDirectoryNames.contains(name) { return false }
        return container(for: directory) == nil
    }

    // MARK: - Scheme parsing

    private static func parseSchemes(_ listOutput: Data) throws -> [String] {
        let openingBrace = UInt8(ascii: "{")
        guard let jsonStart = listOutput.firstIndex(of: openingBrace),
            let object = try JSONSerialization.jsonObject(with: listOutput[jsonStart...]) as? [String: Any]
        else {
            return []
        }
        let listing = (object["workspace"] ?? object["project"]) as? [String: Any]
        return listing?["schemes"] as? [String] ?? []
    }
}
