import Foundation
import XCDriverCore

/// A running hidden copy, a child of the process that started it.
public protocol LiveCopyProcess: AnyObject {
    var processID: Int32 { get }
    /// How the copy ended, or nil while it runs.
    func findExit() -> String?
    /// Closes the copy's pipe, which ends it, and kills it if it stays.
    func stop(log: (String) -> Void)
}

/// The files through which a copy is driven and reports.
public struct CopyFiles: Sendable {
    public let requestFIFO: URL
    public let replyFile: URL
    public let harnessLog: URL

    public init(requestFIFO: URL, replyFile: URL, harnessLog: URL) {
        self.requestFIFO = requestFIFO
        self.replyFile = replyFile
        self.harnessLog = harnessLog
    }
}

/// One start of an app as a hidden copy: the app's binary with the harness loaded into it.
public struct CopyLaunch: Sendable {
    private static let windowTimeoutSeconds: TimeInterval = 30

    let executable: URL
    let arguments: [String]
    let harness: URL
    /// The harness ends the copy by itself after this long.
    let limitSeconds: Int
    /// The harness's proof of itself to run instead of a normal start.
    let proof: String?

    public init(executable: URL, arguments: [String], harness: URL, limitSeconds: Int, proof: String? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.harness = harness
        self.limitSeconds = limitSeconds
        self.proof = proof
    }

    // MARK: Arguments

    private static let cleanStore = "--clean-store"
    private static let fixturePrefix = "--fixture="
    private static let ignoreState = "-ApplePersistenceIgnoreState"
    private static let noPredictions = "--no-inline-predictions"

    /// The preference pair goes first: after a "--" argument the app opens no window. The app always gets a prepared
    /// data set or an empty store, never the owner's library.
    public static func arguments(fixture: String?) -> [String] {
        [ignoreState, "YES", fixture.map { fixturePrefix + $0 } ?? cleanStore, noPredictions]
    }

    /// The arguments of a copy that a test launches with `testArguments`. A test that names neither a prepared data
    /// set nor an empty store is refused: it expects the user's own library, which a copy never opens.
    public static func arguments(forTestLaunch testArguments: [String]) throws -> [String] {
        let fixtureArgument = testArguments.first { $0.hasPrefix(fixturePrefix) }
        guard fixtureArgument != nil || testArguments.contains(cleanStore) else {
            throw LiveCopyError(
                "A launch needs \(fixturePrefix) or \(cleanStore): a hidden copy never opens a real library")
        }
        let given = arguments(fixture: fixtureArgument.map { String($0.dropFirst(fixturePrefix.count)) })
        var own = testArguments
        // The preference and its value go together; a "YES" of the test's own stays.
        while let index = own.firstIndex(of: ignoreState) {
            own.removeSubrange(index..<min(index + 2, own.endIndex))
        }
        return given + own.filter { $0 != cleanStore && $0 != noPredictions && !$0.hasPrefix(fixturePrefix) }
    }

    // MARK: Starting

    /// Starts the copy and returns once it has a window.
    public func startAndAwaitWindow(files: CopyFiles, log: (String) -> Void) throws -> SpawnedCopy {
        let copy = try spawn(files: files)
        do {
            let pipe = LiveCopyPipe(requestFIFO: files.requestFIFO, replyFile: files.replyFile)
            let response = try pipe.exchange(.hello, timeoutSeconds: Self.windowTimeoutSeconds)
            guard response.exitCode == 0 else {
                throw LiveCopyError(response.message ?? "The hidden copy opened no window")
            }
            return copy
        } catch {
            log("The hidden copy did not start: \(Self.tail(of: files.harnessLog))")
            copy.stop(log: log)
            throw error
        }
    }

    public func spawn(files: CopyFiles) throws -> SpawnedCopy {
        let fifo = files.requestFIFO
        guard mkfifo(fifo.path, 0o600) == 0 else {
            throw LiveCopyError("Cannot create the pipe \(fifo.path): \(String(cString: strerror(errno)))")
        }
        // A reader of our own for the moment it takes to open the writer and to start the copy, so that neither blocks.
        let reader = open(fifo.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        defer { if reader >= 0 { close(reader) } }
        let writer = open(fifo.path, O_WRONLY | O_CLOEXEC)
        guard reader >= 0, writer >= 0 else {
            throw LiveCopyError("Cannot open the pipe \(fifo.path): \(String(cString: strerror(errno)))")
        }

        // What the app answers and logs holds its text, so only this user may read it.
        for file in [files.replyFile, files.harnessLog] {
            guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
            else { throw LiveCopyError("Cannot create \(file.path)") }
        }

        var environment = try DetachedProcess.makeEnvironment()
        environment += ["HARNESS=1", "DYLD_INSERT_LIBRARIES=\(harness.path)", "HARNESS_LIMIT=\(limitSeconds)"]
        // The app's `Logger` lines then reach its standard error, which `logs` reads, as on the desktop.
        environment.append("OS_ACTIVITY_DT_MODE=YES")
        if let proof { environment.append("HARNESS_PROVE_VISIBLE=\(proof)") }
        do {
            let processID = try DetachedProcess.spawn(
                executablePath: executable.path, arguments: [executable.path] + arguments, environment: environment,
                logPath: files.replyFile.path, standardInputPath: fifo.path, standardErrorPath: files.harnessLog.path)
            return SpawnedCopy(processID: processID, writer: writer)
        } catch {
            close(writer)
            throw error
        }
    }

    /// The last lines the harness wrote, without the watchdog's heartbeat.
    public static func tail(of log: URL) -> String {
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        let lines = text.split(separator: "\n").filter { !$0.contains("beat samples") && !$0.contains("drag blocked") }
        return lines.suffix(6).joined(separator: " | ")
    }
}

/// A child process of this one, and the write end of the pipe that is its standard input.
public final class SpawnedCopy: LiveCopyProcess {
    private static let quitWaitSeconds: TimeInterval = 5

    public let processID: Int32
    private var writer: Int32?
    private var exit: String?

    init(processID: Int32, writer: Int32) {
        self.processID = processID
        self.writer = writer
    }

    public func writeLine(_ line: Data) {
        guard let writer else { return }
        let bytes = line + [UInt8(ascii: "\n")]
        _ = bytes.withUnsafeBytes { write(writer, $0.baseAddress!, $0.count) }
    }

    public func findExit() -> String? {
        if let exit { return exit }
        var status: Int32 = 0
        guard waitpid(processID, &status, WNOHANG) == processID else { return nil }
        let signalNumber = status & 0x7f
        exit = signalNumber == 0 ? "exit \((status >> 8) & 0xff)" : "signal \(signalNumber)"
        return exit
    }

    public func waitForExit(seconds: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(seconds)
        while findExit() == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        return findExit()
    }

    public func stop(log: (String) -> Void) {
        if let writer { close(writer) }
        writer = nil
        guard waitForExit(seconds: Self.quitWaitSeconds) == nil else { return }
        // Still our unreaped child, so the pid cannot belong to another process.
        kill(processID, SIGKILL)
        log("Killed the hidden copy, pid \(processID), which did not end when its pipe closed")
        _ = waitForExit(seconds: Self.quitWaitSeconds)
    }
}
