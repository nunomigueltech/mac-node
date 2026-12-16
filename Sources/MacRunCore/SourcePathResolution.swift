import Foundation

public enum SourcePathError: Error, Equatable, CustomStringConvertible {
    case invalidValue(option: String, value: String, reason: String)
    case escapesSource(option: String, value: String)
    case notFound(option: String, value: String)

    public var description: String {
        switch self {
        case .invalidValue(let option, let value, let reason):
            return "Invalid value \"\(value)\" for \(option): \(reason)"
        case .escapesSource(let option, let value):
            return "\(option) \"\(value)\" resolves outside the synced source tree"
        case .notFound(let option, let value):
            return "\(option) \"\(value)\" does not exist in the synced source tree"
        }
    }
}

/// Client-supplied paths are relative to the synced source tree and must never leave it,
/// including through symlinks inside the tree.
public enum SourcePathResolution {
    public static func resolve(_ relativePath: String, within sourceRoot: URL, option: String) throws -> URL {
        if let reason = invalidReason(for: relativePath) {
            throw SourcePathError.invalidValue(option: option, value: relativePath, reason: reason)
        }

        let realRoot = try realPath(of: sourceRoot.path(percentEncoded: false), option: option, value: relativePath)
        let candidate = sourceRoot.appending(path: relativePath).path(percentEncoded: false)
        let realCandidate = try realPath(of: candidate, option: option, value: relativePath)

        let rootComponents = URL(filePath: realRoot).pathComponents
        let candidateComponents = URL(filePath: realCandidate).pathComponents
        guard candidateComponents.starts(with: rootComponents) else {
            throw SourcePathError.escapesSource(option: option, value: relativePath)
        }
        return URL(filePath: realCandidate)
    }

    private static func invalidReason(for relativePath: String) -> String? {
        if relativePath.isEmpty { return "must not be empty" }
        if relativePath.hasPrefix("/") { return "must be relative to the source directory, not absolute" }
        if relativePath.hasPrefix("-") { return "must not start with \"-\"" }
        if relativePath.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
            return "must not contain NUL or line break characters"
        }
        if relativePath.split(separator: "/", omittingEmptySubsequences: false).contains("..") {
            return "must not contain \"..\" components"
        }
        return nil
    }

    private static func realPath(of path: String, option: String, value: String) throws -> String {
        guard let resolved = realpath(path, nil) else {
            throw SourcePathError.notFound(option: option, value: value)
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
