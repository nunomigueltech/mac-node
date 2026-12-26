import CryptoKit
import Foundation

public struct WorkspaceID: Hashable, Sendable, CustomStringConvertible {
    private static let length = 16
    private static let lowercaseHexDigits = Set("0123456789abcdef")

    public let rawValue: String

    public init?(validating rawValue: String) {
        guard rawValue.count == Self.length, rawValue.allSatisfy(Self.lowercaseHexDigits.contains) else {
            return nil
        }
        self.rawValue = rawValue
    }

    public static func forSourcePath(_ sourcePath: String) -> WorkspaceID {
        let digest = SHA256.hash(data: Data(sourcePath.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return WorkspaceID(rawValue: String(hex.prefix(length)))
    }

    private init(rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

public struct LastJobResult: Codable, Sendable, Equatable {
    public let jobID: String
    public let action: JobAction
    public let platform: Platform
    public let kind: TestKind?
    public let outcome: JobOutcome
    public let finishedAt: Date

    public init(
        jobID: String,
        action: JobAction,
        platform: Platform,
        kind: TestKind?,
        outcome: JobOutcome,
        finishedAt: Date
    ) {
        self.jobID = jobID
        self.action = action
        self.platform = platform
        self.kind = kind
        self.outcome = outcome
        self.finishedAt = finishedAt
    }

    private enum CodingKeys: String, CodingKey {
        case jobID = "job_id"
        case action
        case platform
        case kind
        case outcome
        case finishedAt = "finished_at"
    }
}

public struct WorkspaceMeta: Codable, Sendable, Equatable {
    public var sourcePath: String
    public var branch: String?
    public var createdAt: Date
    public var lastUsedAt: Date
    public var lastResult: LastJobResult?
    /// Who the workspace belongs to; absent in metas written before clients existed, which means `agent`.
    public var client: ClientKind?

    /// The owner of the workspace; an absent `client` means `agent`.
    public var recordedClient: ClientKind { client ?? .agent }

    public init(
        sourcePath: String,
        branch: String?,
        createdAt: Date,
        lastUsedAt: Date,
        lastResult: LastJobResult?,
        client: ClientKind? = nil
    ) {
        self.sourcePath = sourcePath
        self.branch = branch
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
        self.lastResult = lastResult
        self.client = client
    }

    private enum CodingKeys: String, CodingKey {
        case sourcePath = "source_path"
        case branch
        case createdAt = "created_at"
        case lastUsedAt = "last_used_at"
        case lastResult = "last_result"
        case client
    }
}

public struct WorkspaceLayout: Sendable {
    public let directory: URL

    public var sourceDirectory: URL { directory.appending(path: "src", directoryHint: .isDirectory) }
    public var derivedDataDirectory: URL { directory.appending(path: "DerivedData", directoryHint: .isDirectory) }
    public var resultsDirectory: URL { directory.appending(path: "results", directoryHint: .isDirectory) }
    /// SwiftPM's `--scratch-path` for package jobs, under `derivedDataDirectory`.
    var packageScratchDirectory: URL { derivedDataDirectory.appending(path: "SwiftPM", directoryHint: .isDirectory) }
    /// SwiftPM's `--scratch-path` for the UI tests of `hidden-ui` jobs, under `derivedDataDirectory`.
    var hiddenUIScratchDirectory: URL { derivedDataDirectory.appending(path: "HiddenUI/build", directoryHint: .isDirectory) }
    /// The folders that test processes SwiftPM started run from.
    var testScratchDirectories: [URL] { [packageScratchDirectory, hiddenUIScratchDirectory] }
    public var metaFile: URL { directory.appending(path: "meta.json") }

    public func resultsDirectory(for job: JobID) -> URL {
        resultsDirectory.appending(path: job.rawValue, directoryHint: .isDirectory)
    }
}

public enum WorkspaceError: Error, CustomStringConvertible {
    case notFound(WorkspaceID)

    public var description: String {
        switch self {
        case .notFound(let id):
            "Workspace \(id) does not exist; run mac-run workspace-init first"
        }
    }
}

public struct WorkspaceStore: Sendable {
    private let paths: MacTestPaths

    public init(paths: MacTestPaths) {
        self.paths = paths
    }

    public func layout(for id: WorkspaceID) -> WorkspaceLayout {
        WorkspaceLayout(directory: paths.workspaceDirectory(id: id.rawValue))
    }

    /// Idempotent: an existing workspace keeps its created_at, last_result and source_path,
    /// and keeps its client unless one is given.
    public func initialize(
        sourcePath: String, branch: String?, client: ClientKind? = nil, now: Date
    ) throws -> WorkspaceID {
        let id = WorkspaceID.forSourcePath(sourcePath)
        let layout = layout(for: id)
        for directory in [layout.sourceDirectory, layout.derivedDataDirectory, layout.resultsDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        var meta =
            (try? readMeta(id))
            ?? WorkspaceMeta(sourcePath: sourcePath, branch: nil, createdAt: now, lastUsedAt: now, lastResult: nil)
        meta.lastUsedAt = now
        if let branch {
            meta.branch = branch
        }
        if let client {
            meta.client = client
        }
        try writeMeta(meta, for: id)
        return id
    }

    /// The folders under workspaces/ whose names are workspace ids, in id order. Links are not followed.
    public func listWorkspaceIDs() throws -> [WorkspaceID] {
        guard FileManager.default.fileExists(atPath: paths.workspacesDirectory.path) else { return [] }
        let entryNames = try FileManager.default.contentsOfDirectory(atPath: paths.workspacesDirectory.path)
        return entryNames.compactMap { WorkspaceID(validating: $0) }
            .filter { isRealDirectory(layout(for: $0).directory) }
            .sorted { $0.rawValue < $1.rawValue }
    }

    public func readMeta(_ id: WorkspaceID) throws -> WorkspaceMeta {
        let metaFile = layout(for: id).metaFile
        guard FileManager.default.fileExists(atPath: metaFile.path) else {
            throw WorkspaceError.notFound(id)
        }
        return try ContractJSON.read(WorkspaceMeta.self, from: metaFile)
    }

    public func recordJobStarted(_ id: WorkspaceID, at date: Date) throws {
        var meta = try readMeta(id)
        meta.lastUsedAt = date
        try writeMeta(meta, for: id)
    }

    public func recordJobFinished(_ id: WorkspaceID, result: LastJobResult) throws {
        var meta = try readMeta(id)
        meta.lastResult = result
        meta.lastUsedAt = result.finishedAt
        try writeMeta(meta, for: id)
    }

    private func isRealDirectory(_ url: URL) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.type] as? FileAttributeType == .typeDirectory
    }

    private func writeMeta(_ meta: WorkspaceMeta, for id: WorkspaceID) throws {
        try ContractJSON.write(meta, to: layout(for: id).metaFile)
    }
}
