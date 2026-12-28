import Foundation

public struct ProcessOutput: Sendable {
    public let exitStatus: Int32
    public let standardOutput: Data
    public let standardError: Data
}

public enum ProcessRunnerError: Error, LocalizedError {
    case executablePathIsNotAbsolute(String)
    case cannotOpenLogFile(URL, errno: Int32)
    case timedOut(executablePath: String, arguments: [String], seconds: TimeInterval)

    public var errorDescription: String? {
        switch self {
        case .executablePathIsNotAbsolute(let path):
            "Executable path '\(path)' is not absolute; processes are never looked up through PATH."
        case .cannotOpenLogFile(let url, let code):
            "Cannot open log file \(url.path): \(String(cString: strerror(code)))"
        case .timedOut(let executablePath, let arguments, let seconds):
            "\(([executablePath] + arguments).joined(separator: " ")) did not finish within \(Int(seconds.rounded(.up))) s and was killed."
        }
    }
}

/// Runs executables by absolute path, never through a shell.
public enum ProcessRunner {
    private static let signalExitStatusOffset: Int32 = 128

    /// Runs to completion, capturing stdout and stderr. `additionalEnvironment` is added to this process's own.
    /// A child still running after `timeoutSeconds` is killed with SIGKILL and `timedOut` is thrown.
    public static func run(
        _ executablePath: String,
        _ arguments: [String],
        currentDirectory: URL? = nil,
        timeoutSeconds: TimeInterval? = nil,
        additionalEnvironment: [String: String] = [:]
    ) throws -> ProcessOutput {
        let process = try makeProcess(
            executablePath, arguments, currentDirectory: currentDirectory, additionalEnvironment: additionalEnvironment)
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        try process.run()
        let deadline = timeoutSeconds.map { KillAtDeadline(process, after: $0) }
        // Both pipes are drained concurrently so a full pipe buffer cannot block the child.
        let errorReader = BackgroundPipeReader(errorPipe.fileHandleForReading)
        let standardOutput = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let standardError = errorReader.waitForData()
        process.waitUntilExit()

        if let deadline, let timeoutSeconds, deadline.finish() {
            throw ProcessRunnerError.timedOut(
                executablePath: executablePath, arguments: arguments, seconds: timeoutSeconds)
        }
        return ProcessOutput(
            exitStatus: exitStatus(of: process),
            standardOutput: standardOutput,
            standardError: standardError
        )
    }

    /// Runs to completion with stdout and stderr appended to `logFile`.
    /// `onLaunch` receives the child's pid right after launch.
    /// A child still running after `timeoutSeconds` is killed with SIGKILL and `timedOut` is thrown.
    /// Returns the exit status, or 128 + signal when the child was killed by a signal.
    public static func runAppendingOutput(
        _ executablePath: String,
        _ arguments: [String],
        currentDirectory: URL?,
        logFile: URL,
        timeoutSeconds: TimeInterval? = nil,
        additionalEnvironment: [String: String] = [:],
        onLaunch: (@Sendable (Int32) -> Void)? = nil
    ) throws -> Int32 {
        let process = try makeProcess(
            executablePath, arguments, currentDirectory: currentDirectory, additionalEnvironment: additionalEnvironment)
        let logDescriptor = open(logFile.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        guard logDescriptor >= 0 else {
            throw ProcessRunnerError.cannotOpenLogFile(logFile, errno: errno)
        }
        let logHandle = FileHandle(fileDescriptor: logDescriptor, closeOnDealloc: false)
        defer { try? logHandle.close() }
        process.standardOutput = logHandle
        process.standardError = logHandle

        try process.run()
        let deadline = timeoutSeconds.map { KillAtDeadline(process, after: $0) }
        onLaunch?(process.processIdentifier)
        process.waitUntilExit()
        if let deadline, let timeoutSeconds, deadline.finish() {
            throw ProcessRunnerError.timedOut(
                executablePath: executablePath, arguments: arguments, seconds: timeoutSeconds)
        }
        return exitStatus(of: process)
    }

    private static func makeProcess(
        _ executablePath: String,
        _ arguments: [String],
        currentDirectory: URL?,
        additionalEnvironment: [String: String]
    ) throws -> Process {
        guard executablePath.hasPrefix("/") else {
            throw ProcessRunnerError.executablePathIsNotAbsolute(executablePath)
        }
        let process = Process()
        process.executableURL = URL(filePath: executablePath)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        if !additionalEnvironment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(additionalEnvironment) { _, added in added }
        }
        return process
    }

    private static func exitStatus(of process: Process) -> Int32 {
        switch process.terminationReason {
        case .uncaughtSignal: signalExitStatusOffset + process.terminationStatus
        default: process.terminationStatus
        }
    }
}

/// Kills the process when the deadline passes before `finish()` is called.
private final class KillAtDeadline: @unchecked Sendable {
    /// A queue of its own: on the shared pool, blocked work can take every thread and the deadline never fires.
    private static let queue = DispatchQueue(label: "mac-run.process-deadline")

    private let stateLock = NSLock()
    private var hasKilledProcess = false
    private var isFinished = false

    init(_ process: Process, after seconds: TimeInterval) {
        Self.queue.asyncAfter(deadline: .now() + seconds) { [self] in
            stateLock.withLock {
                guard !isFinished, process.isRunning else { return }
                kill(process.processIdentifier, SIGKILL)
                hasKilledProcess = true
            }
        }
    }

    /// Stops the deadline from firing. Returns whether it already killed the process.
    func finish() -> Bool {
        stateLock.withLock {
            isFinished = true
            return hasKilledProcess
        }
    }
}

private final class BackgroundPipeReader: @unchecked Sendable {
    private let finished = DispatchSemaphore(value: 0)
    private var data = Data()

    init(_ handle: FileHandle) {
        Thread.detachNewThread { [self] in
            data = handle.readDataToEndOfFile()
            finished.signal()
        }
    }

    func waitForData() -> Data {
        finished.wait()
        return data
    }
}
