import Foundation
import XCDriverCore

/// A running hidden copy, a child of the process that started it.
public protocol LiveCopyProcess: AnyObject {
    var processID: Int32 { get }
    /// The database files the copy held open once it had its window.
    var openDatabases: [String] { get }
    /// How the copy ended, or nil while it runs.
    func findExit() -> String?
    /// Asks the app to quit, as its Quit item does, so that what it saves on quitting is saved; a copy that stays
    /// for `CopyWaits.exitSeconds`, or until `isAbandoned` answers yes, is killed. Returns whether it had to be.
    func quit(log: (String) -> Void, isAbandoned: () -> Bool) -> Bool
    /// Closes the copy's pipe, which ends it, and kills it if it stays.
    func stop(log: (String) -> Void)
}

/// How long the steps of quitting a copy and starting one may take.
public enum CopyWaits {
    /// For a copy to end once it is asked to quit or its pipe is closed; then it is killed.
    public static let exitSeconds: TimeInterval = 5
    /// For a started copy to have its window and its database.
    public static let windowSeconds: TimeInterval = 30
    /// A quit, then a start that fails, and the end of that copy.
    public static let slowestRestartSeconds = exitSeconds + windowSeconds + exitSeconds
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
    let executable: URL
    let arguments: [String]
    let harness: URL
    /// The harness ends the copy by itself after this long.
    let limitSeconds: Int
    /// The harness's proof of itself to run instead of a normal start.
    let proof: String?
    /// The harness empties the copy's own preferences before the app reads them.
    let emptiesPreferences: Bool
    /// The harness draws its own menus and leaves AppKit's alone, because the menu proof failed.
    let drawsMenuStandIns: Bool
    /// The look the copy sees as the system's; nil leaves a copy as it starts, which is light.
    let systemAppearance: AppearanceMode?
    let isKeyboardNavigationOn: Bool

    public init(
        executable: URL, arguments: [String], harness: URL, limitSeconds: Int, proof: String? = nil,
        emptiesPreferences: Bool = false, drawsMenuStandIns: Bool = false, systemAppearance: AppearanceMode? = nil,
        isKeyboardNavigationOn: Bool = false
    ) {
        self.executable = executable
        self.arguments = arguments
        self.harness = harness
        self.limitSeconds = limitSeconds
        self.proof = proof
        self.emptiesPreferences = emptiesPreferences
        self.drawsMenuStandIns = drawsMenuStandIns
        self.systemAppearance = systemAppearance
        self.isKeyboardNavigationOn = isKeyboardNavigationOn
    }

    // MARK: Arguments

    private static let cleanStore = "--clean-store"
    private static let fixturePrefix = "--fixture="
    private static let ignoreState = "-ApplePersistenceIgnoreState"
    private static let noPredictions = "--no-inline-predictions"
    private static let keptStorePrefix = "--kept-store="

    /// The preference pair goes first: after a "--" argument the app opens no window. The app always gets a prepared
    /// data set or an empty store, never the owner's library. With `keptStore`, a build that knows the argument keeps
    /// the store under that name; other builds ignore it. `extra` are a caller's own, checked by
    /// `checkLaunchArguments`.
    public static func arguments(fixture: String?, keptStore: String? = nil, extra: [String] = []) -> [String] {
        [ignoreState, "YES", fixture.map { fixturePrefix + $0 } ?? cleanStore, noPredictions]
            + (keptStore.map { [keptStorePrefix + $0] } ?? []) + extra
    }

    /// The names that choose the data a copy opens, and `render-screens`, which writes pictures and quits.
    private static let reservedNames: Set<String> = ["clean-store", "fixture", "kept-store", "render-screens"]
    /// A trial build's own arguments, which act on its sample book and on the helper that erases.
    private static let reservedPrefixes = ["workshop-", "swap-"]

    /// Refuses launch arguments that a caller may not give a live app. Only `--name` and `--name=value` pass: a bare
    /// `--` would leave the app without a window, a `-Name value` pair sets a preference and a bare path opens a file.
    public static func checkLaunchArguments(_ arguments: [String]) throws {
        for argument in arguments {
            guard let match = argument.wholeMatch(of: /--([A-Za-z0-9][A-Za-z0-9-]*)(=.*)?/) else {
                throw LiveCopyError("A live app takes only --name or --name=value as a launch argument, not \(argument.debugDescription)")
            }
            let name = String(match.1)
            guard !reservedNames.contains(name), !reservedPrefixes.contains(where: name.hasPrefix) else {
                throw LiveCopyError("--\(name) is not allowed: a live app's data and way of running are set by mac-node")
            }
        }
    }

    /// The arguments of a copy that a test launches with `testArguments`. A test that names no prepared data set, empty
    /// store or kept store is refused: it expects the user's own library, which a copy never opens. A test that names
    /// only a kept store gets an empty store too, so a build that does not know the argument opens no library.
    public static func arguments(forTestLaunch testArguments: [String]) throws -> [String] {
        let fixtureArgument = testArguments.first { $0.hasPrefix(fixturePrefix) }
        let namesKeptStore = testArguments.contains { $0.hasPrefix(keptStorePrefix) }
        guard fixtureArgument != nil || testArguments.contains(cleanStore) || namesKeptStore else {
            throw LiveCopyError(
                "A launch needs \(fixturePrefix), \(cleanStore) or \(keptStorePrefix): "
                    + "a hidden copy never opens a real library")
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

    /// Starts the copy and returns once it has a window. Once `isAbandoned` answers yes, the start fails.
    public func startAndAwaitWindow(
        files: CopyFiles, log: (String) -> Void, isAbandoned: () -> Bool = { false }
    ) throws -> SpawnedCopy {
        let copy = try spawn(files: files)
        do {
            let response = try copy.pipe.exchange(
                .hello, timeoutSeconds: CopyWaits.windowSeconds, isAbandoned: isAbandoned)
            guard response.exitCode == 0 else {
                throw LiveCopyError(response.message ?? "The hidden copy opened no window")
            }
            copy.openDatabases = response.openDatabases ?? []
            return copy
        } catch {
            log("The hidden copy did not start: \(Self.tail(of: files.harnessLog))")
            copy.stop(log: log)
            throw error
        }
    }

    public func spawn(files: CopyFiles) throws -> SpawnedCopy {
        let fifo = files.requestFIFO
        // A later start in the same session finds the pipe of the earlier one.
        guard mkfifo(fifo.path, 0o600) == 0 || errno == EEXIST else {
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
        // A later start adds to the harness's log, in which `logs` has its place.
        let hasHarnessLog = FileManager.default.fileExists(atPath: files.harnessLog.path)
        for file in hasHarnessLog ? [files.replyFile] : [files.replyFile, files.harnessLog] {
            guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
            else { throw LiveCopyError("Cannot create \(file.path)") }
        }
        let harnessLog = try FileHandle(forWritingTo: files.harnessLog)
        defer { try? harnessLog.close() }
        try harnessLog.seekToEnd()
        try harnessLog.write(contentsOf: Data("\(CopyEnd.startLine)\n".utf8))

        var environment = try DetachedProcess.makeEnvironment()
        environment += ["HARNESS=1", "DYLD_INSERT_LIBRARIES=\(harness.path)", "HARNESS_LIMIT=\(limitSeconds)"]
        // The app's `Logger` lines then reach its standard error, which `logs` reads, as on the desktop.
        environment.append("OS_ACTIVITY_DT_MODE=YES")
        if emptiesPreferences { environment.append("HARNESS_EMPTY_PREFERENCES=1") }
        if drawsMenuStandIns { environment.append("HARNESS_STAND_IN_MENUS=1") }
        if let systemAppearance { environment.append("HARNESS_APPEARANCE=\(systemAppearance.rawValue)") }
        if isKeyboardNavigationOn { environment.append("\(KeyboardNavigation.environmentVariable)=1") }
        if let proof { environment.append("HARNESS_PROVE_VISIBLE=\(proof)") }
        do {
            let processID = try DetachedProcess.spawn(
                executablePath: executable.path, arguments: [executable.path] + arguments, environment: environment,
                logPath: files.replyFile.path, standardInputPath: fifo.path, standardErrorPath: files.harnessLog.path)
            let pipe = LiveCopyPipe(files: files)
            return SpawnedCopy(processID: processID, writer: writer, pipe: pipe)
        } catch {
            close(writer)
            throw error
        }
    }

    /// The last lines the harness wrote, without the watchdog's heartbeat and a crash's backtrace, which would push out
    /// the lines that say what happened.
    public static func tail(of log: URL) -> String {
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        let lines = text.split(separator: "\n").filter {
            !$0.contains("beat samples") && !$0.contains("drag blocked") && !$0.hasPrefix("GUARD CRASH ")
        }
        return lines.suffix(6).joined(separator: " | ")
    }
}

/// A child process of this one, and the write end of the pipe that is its standard input.
public final class SpawnedCopy: LiveCopyProcess {
    public let processID: Int32
    public fileprivate(set) var openDatabases: [String] = []
    fileprivate let pipe: LiveCopyPipe
    private var writer: Int32?
    private var exit: String?

    init(processID: Int32, writer: Int32, pipe: LiveCopyPipe) {
        self.processID = processID
        self.writer = writer
        self.pipe = pipe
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

    public func waitForExit(seconds: TimeInterval, isAbandoned: () -> Bool = { false }) -> String? {
        let deadline = Date().addingTimeInterval(seconds)
        while findExit() == nil, Date() < deadline, !isAbandoned() { Thread.sleep(forTimeInterval: 0.05) }
        return findExit()
    }

    public func stop(log: (String) -> Void) {
        if let writer { close(writer) }
        writer = nil
        guard waitForExit(seconds: CopyWaits.exitSeconds) == nil else { return }
        killAndReap(after: "did not end when its pipe closed", log: log)
    }

    public func quit(log: (String) -> Void, isAbandoned: () -> Bool) -> Bool {
        // One limit for the answer and the exit together.
        let deadline = Date().addingTimeInterval(CopyWaits.exitSeconds)
        do {
            _ = try pipe.exchange(.quit, timeoutSeconds: CopyWaits.exitSeconds, isAbandoned: isAbandoned)
        } catch {
            log("The hidden copy did not answer the quit request: \(error)")
        }
        let isStillRunning = waitForExit(seconds: deadline.timeIntervalSinceNow, isAbandoned: isAbandoned) == nil
        if isStillRunning { killAndReap(after: "did not quit", log: log) }
        stop(log: log)
        return isStillRunning
    }

    private func killAndReap(after failure: String, log: (String) -> Void) {
        // Still our unreaped child, so the pid cannot belong to another process.
        kill(processID, SIGKILL)
        log("Killed the hidden copy, pid \(processID), which \(failure)")
        _ = waitForExit(seconds: CopyWaits.exitSeconds)
    }
}
