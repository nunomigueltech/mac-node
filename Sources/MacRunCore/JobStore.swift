import Foundation

/// JSON conventions of the on-disk contract shared with the TypeScript client.
enum ContractJSON {
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static func write<Value: Encodable>(_ value: Value, to file: URL) throws {
        try makeEncoder().encode(value).write(to: file, options: .atomic)
    }

    static func read<Value: Decodable>(_ type: Value.Type, from file: URL) throws -> Value {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: Data(contentsOf: file))
    }
}

public struct JobID: Hashable, Sendable, Codable, CustomStringConvertible, Comparable {
    private static let randomSuffixByteCount = 3
    private static let lowercaseHexDigits = Set("0123456789abcdef")

    public let rawValue: String

    public init?(validating rawValue: String) {
        let parts = rawValue.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
            Self.isDigits(parts[0], count: 8),
            Self.isDigits(parts[1], count: 6),
            parts[2].count == Self.randomSuffixByteCount * 2,
            parts[2].allSatisfy(Self.lowercaseHexDigits.contains)
        else { return nil }
        self.rawValue = rawValue
    }

    public init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        guard let id = JobID(validating: rawValue) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Invalid job id '\(rawValue)'")
            )
        }
        self = id
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// UTC yyyyMMdd-HHmmss plus six random lowercase hex digits.
    public static func generate(now: Date) -> JobID {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let randomSuffix = (0..<randomSuffixByteCount)
            .map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }
            .joined()
        return JobID(rawValue: "\(formatter.string(from: now))-\(randomSuffix)")
    }

    public var description: String { rawValue }

    public static func < (lhs: JobID, rhs: JobID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    private init(rawValue: String) {
        self.rawValue = rawValue
    }

    private static func isDigits(_ text: Substring, count: Int) -> Bool {
        text.count == count && text.allSatisfy { $0.isASCII && $0.isNumber }
    }
}

public enum JobState: String, Codable, Sendable {
    case queued
    case waitingForLock = "waiting_for_lock"
    case building
    case testing
    case finished
    case failed
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .finished, .failed, .cancelled: true
        case .queued, .waitingForLock, .building, .testing: false
        }
    }
}

public enum JobOutcome: String, Codable, Sendable {
    case passed
    case testsFailed = "tests_failed"
    case buildFailed = "build_failed"
    case lockTimeout = "lock_timeout"
    case cancelled
    case error

    public var exitCode: Int32 {
        switch self {
        case .passed: 0
        case .testsFailed: 1
        case .buildFailed: 2
        case .lockTimeout: 3
        case .cancelled: 5
        case .error: 70
        }
    }
}

public struct JobRequest: Codable, Sendable, Equatable {
    public var workspaceID: String
    public var action: JobAction
    public var platform: Platform
    public var kind: TestKind?
    public var subdir: String?
    public var workspaceFile: String?
    public var project: String?
    public var scheme: String?
    public var device: String?
    public var only: [String]
    public var includePerformance: Bool
    /// Delete the workspace's DerivedData before the job builds.
    public var clean: Bool
    /// Per-test time limit for UI test runs; nil means `XcodebuildInvocation.defaultTestTimeoutSeconds`.
    public var testTimeoutSeconds: Int?
    public var client: ClientKind
    public var lockWaitSeconds: Int
    public var submittedAt: Date

    public init(
        workspaceID: String,
        action: JobAction,
        platform: Platform,
        kind: TestKind?,
        subdir: String?,
        workspaceFile: String?,
        project: String?,
        scheme: String?,
        device: String?,
        only: [String],
        includePerformance: Bool,
        clean: Bool = false,
        testTimeoutSeconds: Int? = nil,
        client: ClientKind,
        lockWaitSeconds: Int,
        submittedAt: Date
    ) {
        self.workspaceID = workspaceID
        self.action = action
        self.platform = platform
        self.kind = kind
        self.subdir = subdir
        self.workspaceFile = workspaceFile
        self.project = project
        self.scheme = scheme
        self.device = device
        self.only = only
        self.includePerformance = includePerformance
        self.clean = clean
        self.testTimeoutSeconds = testTimeoutSeconds
        self.client = client
        self.lockWaitSeconds = lockWaitSeconds
        self.submittedAt = submittedAt
    }

    private enum CodingKeys: String, CodingKey {
        case workspaceID = "workspace_id"
        case action
        case platform
        case kind
        case subdir
        case workspaceFile = "workspace_file"
        case project
        case scheme
        case device
        case only
        case includePerformance = "include_performance"
        case clean
        case testTimeoutSeconds = "test_timeout_seconds"
        case client
        case lockWaitSeconds = "lock_wait_seconds"
        case submittedAt = "submitted_at"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        workspaceID = try values.decode(String.self, forKey: .workspaceID)
        action = try values.decode(JobAction.self, forKey: .action)
        platform = try values.decode(Platform.self, forKey: .platform)
        kind = try values.decodeIfPresent(TestKind.self, forKey: .kind)
        subdir = try values.decodeIfPresent(String.self, forKey: .subdir)
        workspaceFile = try values.decodeIfPresent(String.self, forKey: .workspaceFile)
        project = try values.decodeIfPresent(String.self, forKey: .project)
        scheme = try values.decodeIfPresent(String.self, forKey: .scheme)
        device = try values.decodeIfPresent(String.self, forKey: .device)
        only = try values.decode([String].self, forKey: .only)
        includePerformance = try values.decode(Bool.self, forKey: .includePerformance)
        clean = try values.decodeIfPresent(Bool.self, forKey: .clean) ?? false
        testTimeoutSeconds = try values.decodeIfPresent(Int.self, forKey: .testTimeoutSeconds)
        client = try values.decode(ClientKind.self, forKey: .client)
        lockWaitSeconds = try values.decode(Int.self, forKey: .lockWaitSeconds)
        submittedAt = try values.decode(Date.self, forKey: .submittedAt)
    }

    /// `clean` is written only when set, like the other optional fields.
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(workspaceID, forKey: .workspaceID)
        try values.encode(action, forKey: .action)
        try values.encode(platform, forKey: .platform)
        try values.encodeIfPresent(kind, forKey: .kind)
        try values.encodeIfPresent(subdir, forKey: .subdir)
        try values.encodeIfPresent(workspaceFile, forKey: .workspaceFile)
        try values.encodeIfPresent(project, forKey: .project)
        try values.encodeIfPresent(scheme, forKey: .scheme)
        try values.encodeIfPresent(device, forKey: .device)
        try values.encode(only, forKey: .only)
        try values.encode(includePerformance, forKey: .includePerformance)
        if clean { try values.encode(true, forKey: .clean) }
        try values.encodeIfPresent(testTimeoutSeconds, forKey: .testTimeoutSeconds)
        try values.encode(client, forKey: .client)
        try values.encode(lockWaitSeconds, forKey: .lockWaitSeconds)
        try values.encode(submittedAt, forKey: .submittedAt)
    }
}

public struct JobStatus: Codable, Sendable, Equatable {
    public var state: JobState
    public var message: String
    public var updatedAt: Date
    public var outcome: JobOutcome?
    public var exitCode: Int32?
    /// The names of the locks the job waits for; set only in state `waiting_for_lock`.
    public var waitingFor: [String]?

    public init(
        state: JobState,
        message: String,
        updatedAt: Date,
        outcome: JobOutcome? = nil,
        exitCode: Int32? = nil,
        waitingFor: [String]? = nil
    ) {
        self.state = state
        self.message = message
        self.updatedAt = updatedAt
        self.outcome = outcome
        self.exitCode = exitCode
        self.waitingFor = waitingFor
    }

    private enum CodingKeys: String, CodingKey {
        case state
        case message
        case updatedAt = "updated_at"
        case outcome
        case exitCode = "exit_code"
        case waitingFor = "waiting_for"
    }
}

public struct JobResult: Codable, Sendable, Equatable {
    public var outcome: JobOutcome
    public var exitCode: Int32
    public var resultsDirectory: String
    public var finishedAt: Date

    public init(outcome: JobOutcome, exitCode: Int32, resultsDirectory: String, finishedAt: Date) {
        self.outcome = outcome
        self.exitCode = exitCode
        self.resultsDirectory = resultsDirectory
        self.finishedAt = finishedAt
    }

    private enum CodingKeys: String, CodingKey {
        case outcome
        case exitCode = "exit_code"
        case resultsDirectory = "results_directory"
        case finishedAt = "finished_at"
    }
}

public struct LogChunk: Sendable, Equatable {
    public let text: String
    public let nextOffset: UInt64
    public let isTruncated: Bool

    public init(text: String, nextOffset: UInt64, isTruncated: Bool) {
        self.text = text
        self.nextOffset = nextOffset
        self.isTruncated = isTruncated
    }
}

enum LogFile {
    static func appendLine(_ line: String, to logFile: URL) throws {
        let descriptor = open(logFile.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: Data((line + "\n").utf8))
        try handle.close()
    }
}

public struct JobFiles: Sendable {
    public let directory: URL

    public var request: URL { directory.appending(path: "request.json") }
    public var status: URL { directory.appending(path: "status.json") }
    public var log: URL { directory.appending(path: "log.txt") }
    public var result: URL { directory.appending(path: "result.json") }
    public var runnerPID: URL { directory.appending(path: "runner.pid") }
    public var runnerLock: URL { directory.appending(path: "runner.lock") }
    public var cancelRequested: URL { directory.appending(path: "cancel-requested") }
}

public enum JobStoreError: Error, CustomStringConvertible {
    case notFound(JobID)

    public var description: String {
        switch self {
        case .notFound(let id): "Job \(id) does not exist"
        }
    }
}

public struct JobStore: Sendable {
    public static let runnerStartGraceSeconds: TimeInterval = 30

    private static let newlineByte = UInt8(ascii: "\n")

    private let paths: MacTestPaths

    public init(paths: MacTestPaths) {
        self.paths = paths
    }

    public func files(for id: JobID) -> JobFiles {
        JobFiles(directory: paths.jobDirectory(id: id.rawValue))
    }

    public func exists(_ id: JobID) -> Bool {
        FileManager.default.fileExists(atPath: files(for: id).directory.path)
    }

    public func create(_ request: JobRequest, now: Date) throws -> JobID {
        try FileManager.default.createDirectory(at: paths.jobsDirectory, withIntermediateDirectories: true)
        var id = JobID.generate(now: now)
        while exists(id) {
            id = JobID.generate(now: now)
        }

        let files = files(for: id)
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: false)
        try ContractJSON.write(request, to: files.request)
        try writeStatus(JobStatus(state: .queued, message: "Queued", updatedAt: now), for: id)
        try Data().write(to: files.log)
        return id
    }

    public func readRequest(_ id: JobID) throws -> JobRequest {
        try read(JobRequest.self, from: files(for: id).request, of: id)
    }

    public func writeStatus(_ status: JobStatus, for id: JobID) throws {
        try ContractJSON.write(status, to: files(for: id).status)
    }

    /// The status exactly as the runner last wrote it, without any derivation.
    public func readStoredStatus(_ id: JobID) throws -> JobStatus {
        try read(JobStatus.self, from: files(for: id).status, of: id)
    }

    /// Reports a runner that died without writing a terminal state as failed. Never writes.
    public func readStatus(_ id: JobID, now: Date) throws -> JobStatus {
        let storedStatus = try readStoredStatus(id)
        if storedStatus.state.isTerminal || LockAcquisition.isHeld(runnerLock(for: id)) {
            return storedStatus
        }
        let isWithinRunnerStartGrace =
            storedStatus.state == .queued
            && now.timeIntervalSince(storedStatus.updatedAt) < Self.runnerStartGraceSeconds
        if isWithinRunnerStartGrace {
            return storedStatus
        }
        let outcome = JobOutcome.error
        return JobStatus(
            state: .failed,
            message: "Runner exited without finishing",
            updatedAt: now,
            outcome: outcome,
            exitCode: outcome.exitCode
        )
    }

    public func appendLog(_ line: String, to id: JobID) throws {
        try LogFile.appendLine(line, to: files(for: id).log)
    }

    /// Reads from `offset` to the end of the log. When more than `maxBytes` are available only the
    /// last `maxBytes` are returned, starting at a line boundary when the tail contains one.
    public func readLog(_ id: JobID, fromOffset offset: UInt64, maxBytes: Int) throws -> LogChunk {
        let handle = try FileHandle(forReadingFrom: files(for: id).log)
        defer { try? handle.close() }

        let size = try handle.seekToEnd()
        guard offset < size else {
            return LogChunk(text: "", nextOffset: size, isTruncated: false)
        }

        let availableByteCount = size - offset
        let isTruncated = availableByteCount > UInt64(maxBytes)
        let startOffset = isTruncated ? size - UInt64(maxBytes) : offset
        try handle.seek(toOffset: startOffset)
        var bytes = try handle.read(upToCount: Int(size - startOffset)) ?? Data()
        if isTruncated, let firstNewline = bytes.firstIndex(of: Self.newlineByte) {
            bytes = bytes[bytes.index(after: firstNewline)...]
        }
        return LogChunk(
            text: String(decoding: bytes, as: UTF8.self),
            nextOffset: size,
            isTruncated: isTruncated
        )
    }

    public func writeResult(_ result: JobResult, for id: JobID) throws {
        try ContractJSON.write(result, to: files(for: id).result)
    }

    public func readResult(_ id: JobID) throws -> JobResult? {
        let resultFile = files(for: id).result
        guard FileManager.default.fileExists(atPath: resultFile.path) else { return nil }
        return try ContractJSON.read(JobResult.self, from: resultFile)
    }

    public func requestCancel(_ id: JobID) throws {
        try Data().write(to: files(for: id).cancelRequested)
    }

    public func isCancelRequested(_ id: JobID) -> Bool {
        FileManager.default.fileExists(atPath: files(for: id).cancelRequested.path)
    }

    public func runnerLock(for id: JobID) -> NamedLock {
        NamedLock(name: "runner \(id)", fileURL: files(for: id).runnerLock)
    }

    /// The live runner holds its runner lock. flock belongs to the open file description, so this is
    /// also correct when asked from inside the runner itself.
    public func isRunnerAlive(_ id: JobID) -> Bool {
        LockAcquisition.isHeld(runnerLock(for: id))
    }

    public func listJobIDs() throws -> [JobID] {
        guard FileManager.default.fileExists(atPath: paths.jobsDirectory.path) else { return [] }
        let entryNames = try FileManager.default.contentsOfDirectory(atPath: paths.jobsDirectory.path)
        return entryNames.compactMap { JobID(validating: $0) }.sorted()
    }

    private func read<Value: Decodable>(_ type: Value.Type, from file: URL, of id: JobID) throws -> Value {
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw JobStoreError.notFound(id)
        }
        return try ContractJSON.read(type, from: file)
    }
}
