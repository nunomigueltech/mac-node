import Foundation

public struct ProcessOutput: Sendable {
    public let exitStatus: Int32
    public let standardOutput: Data
    public let standardError: Data
}

public enum ProcessRunnerError: Error, LocalizedError {
    case executablePathIsNotAbsolute(String)
    case cannotOpenLogFile(URL, errno: Int32)

    public var errorDescription: String? {
        switch self {
        case .executablePathIsNotAbsolute(let path):
            "Executable path '\(path)' is not absolute; processes are never looked up through PATH."
        case .cannotOpenLogFile(let url, let code):
            "Cannot open log file \(url.path): \(String(cString: strerror(code)))"
        }
    }
}

/// Runs executables by absolute path, never through a shell.
public enum ProcessRunner {
    private static let signalExitStatusOffset: Int32 = 128

    /// Runs to completion, capturing stdout and stderr.
    public static func run(
        _ executablePath: String,
        _ arguments: [String],
        currentDirectory: URL? = nil
    ) throws -> ProcessOutput {
        let process = try makeProcess(executablePath, arguments, currentDirectory: currentDirectory)
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        try process.run()
        // Both pipes are drained concurrently so a full pipe buffer cannot block the child.
        let errorReader = BackgroundPipeReader(errorPipe.fileHandleForReading)
        let standardOutput = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let standardError = errorReader.waitForData()
        process.waitUntilExit()

        return ProcessOutput(
            exitStatus: exitStatus(of: process),
            standardOutput: standardOutput,
            standardError: standardError
        )
    }

    /// Runs to completion with stdout and stderr appended to `logFile`.
    /// `onLaunch` receives the child's pid right after launch.
    /// Returns the exit status, or 128 + signal when the child was killed by a signal.
    public static func runAppendingOutput(
        _ executablePath: String,
        _ arguments: [String],
        currentDirectory: URL?,
        logFile: URL,
        onLaunch: (@Sendable (Int32) -> Void)? = nil
    ) throws -> Int32 {
        let process = try makeProcess(executablePath, arguments, currentDirectory: currentDirectory)
        let logDescriptor = open(logFile.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        guard logDescriptor >= 0 else {
            throw ProcessRunnerError.cannotOpenLogFile(logFile, errno: errno)
        }
        let logHandle = FileHandle(fileDescriptor: logDescriptor, closeOnDealloc: false)
        defer { try? logHandle.close() }
        process.standardOutput = logHandle
        process.standardError = logHandle

        try process.run()
        onLaunch?(process.processIdentifier)
        process.waitUntilExit()
        return exitStatus(of: process)
    }

    private static func makeProcess(
        _ executablePath: String,
        _ arguments: [String],
        currentDirectory: URL?
    ) throws -> Process {
        guard executablePath.hasPrefix("/") else {
            throw ProcessRunnerError.executablePathIsNotAbsolute(executablePath)
        }
        let process = Process()
        process.executableURL = URL(filePath: executablePath)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        return process
    }

    private static func exitStatus(of process: Process) -> Int32 {
        switch process.terminationReason {
        case .uncaughtSignal: signalExitStatusOffset + process.terminationStatus
        default: process.terminationStatus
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
