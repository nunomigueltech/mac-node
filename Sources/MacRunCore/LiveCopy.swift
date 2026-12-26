import CryptoKit
import Foundation
import XCDriverCore

/// What a live session needs from the Mac to run the hidden copy of its app. Tests replace it so nothing starts.
protocol LiveCopyHosting: Sendable {
    func requireInstalledHarness() throws
    /// Gives the copied app its own bundle id and keeps it off the Dock, and signs it again.
    func prepare(_ app: SessionApp, bundleID: String) throws -> SessionApp
    /// Proves that the harness keeps this build invisible, then starts the copy and returns once it has a window.
    func start(_ app: SessionApp, files: SessionFiles, fixture: String?, log: (String) -> Void) throws -> any LiveCopyProcess
}

protocol LiveCopyProcess: AnyObject {
    var processID: Int32 { get }
    /// How the copy ended, or nil while it runs.
    func findExit() -> String?
    /// Closes the copy's pipe, which ends it, and kills it if it stays.
    func stop(log: (String) -> Void)
}

extension SessionFiles {
    var liveRequestFIFO: URL { internalDirectory.appending(path: "requests.fifo") }
    var liveReplyFile: URL { internalDirectory.appending(path: "replies.jsonl") }
    var liveHarnessLog: URL { internalDirectory.appending(path: "harness.log") }
}

struct LiveCopy {
    /// The only app that knows the fixture and clean store arguments.
    static let supportedBundleID = "com.carrelwriter"
    static let harnessFileName = "libInject.dylib"

    /// One bundle id, and so one app container, for each slot.
    static func bundleID(of appBundleID: String, in slot: Resource) -> String {
        "\(appBundleID).\(slot.rawValue.replacingOccurrences(of: "-slot", with: ""))"
    }

    /// Why an app with these entitlements could open the owner's real library as a copy, or nil when it cannot.
    static func findEntitlementsProblem(_ entitlements: [String: Any]) -> String? {
        guard entitlements["com.apple.security.app-sandbox"] as? Bool == true else {
            return "is not sandboxed; a live session needs a signed, sandboxed Debug app"
        }
        guard entitlements["com.apple.security.application-groups"] == nil else {
            return "has app groups, which a hidden copy would share with the installed app"
        }
        return nil
    }

    /// The preference pair goes first: after a "--" argument the app opens no window. The app always gets a prepared
    /// data set or an empty store, never the owner's library.
    static func launchArguments(fixture: String?) -> [String] {
        ["-ApplePersistenceIgnoreState", "YES", fixture.map { "--fixture=\($0)" } ?? "--clean-store", "--no-inline-predictions"]
    }

    /// Why the log of the block proof does not show that the harness keeps this build invisible, or nil when it does.
    /// An exit status alone says nothing: a harness that blocked nothing also ends well.
    static func findBlockProofProblem(log: String, exitStatus: String) -> String? {
        let lines = log.split(separator: "\n")
        let verdict = lines.last { $0.hasPrefix("HARNESS PROVE block alive") }
        let appWindow = lines.first { $0.hasPrefix("HARNESS PROVE block appWindow class=") }
        let checks: [(Bool, String)] = [
            (exitStatus == Self.proofPassedExit, "the proof copy ended with \(exitStatus)"),
            (verdict?.contains("onScreenInServer=false") == true, "a window of an unknown class reached the screen"),
            (log.contains("window class=Inject.UnknownProofPanel NEVER ORDERED IN"), "the unknown panel was not refused"),
            (log.contains("window class=Inject.UnknownProofWindow NEVER ORDERED IN"), "the unknown window was not refused"),
            (log.contains("shown-transparent"), "no window of the app was shown"),
            // Without the app's own window in the window server, an empty window list would pass every check.
            (appWindow?.contains("visible=true onScreenInServer=true") == true, "the app's own window was not on screen"),
            (log.contains("childAdded parent=") && !log.contains("childAdded parent=none"), "no child window was tried"),
        ]
        return checks.first { !$0.0 }?.1
    }

    /// The watchdog proof shows one small window past the block; the guard must end the process for it.
    static func isWatchdogProven(log: String, exitStatus: String) -> Bool {
        exitStatus == "exit 97" && log.contains("FIRED visible-window")
    }

    private static let proofPassedExit = "exit 0"
}

/// The real host: the harness beside `mac-run`, `codesign`, and copies started by the session keeper.
struct LiveCopyHost: LiveCopyHosting {
    private static let signTimeoutSeconds: TimeInterval = 120
    private static let proofTimeoutSeconds: TimeInterval = 60
    private static let windowTimeoutSeconds: TimeInterval = 30
    /// The harness ends a copy by itself after the session's longest life and this margin.
    private static let harnessLimitMarginSeconds: TimeInterval = 300

    let tools: any ToolRunning
    let executableDirectory: URL
    /// Holds one marker for each harness build whose watchdog has been proven.
    let provenDirectory: URL

    private var harness: URL { executableDirectory.appending(path: LiveCopy.harnessFileName) }

    func requireInstalledHarness() throws {
        guard FileManager.default.fileExists(atPath: harness.path) else {
            throw CommandLineError.internalFailure("Live sessions need \(harness.path), which is not installed")
        }
    }

    func prepare(_ app: SessionApp, bundleID: String) throws -> SessionApp {
        let appURL = URL(filePath: app.path)
        let entitlements = appURL.deletingLastPathComponent().appending(path: "entitlements.plist")
        try sign(["-d", "--entitlements", entitlements.path, "--xml", app.path])
        let signed = (try? Data(contentsOf: entitlements))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
        if let problem = LiveCopy.findEntitlementsProblem(signed ?? [:]) {
            throw CommandLineError.invalidInput("\(app.path) \(problem)")
        }
        try editInfoPlist(of: appURL, bundleID: bundleID)
        try sign(["--force", "--sign", "-", "--entitlements", entitlements.path, app.path])
        var prepared = app
        prepared.bundleID = bundleID
        return prepared
    }

    private func editInfoPlist(of app: URL, bundleID: String) throws {
        let file = BuiltAppLocation.infoPlistURL(ofApp: app, platform: .macos)
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil)
        guard var entries = plist as? [String: Any] else {
            throw CommandLineError.internalFailure("\(file.path) is not a dictionary")
        }
        entries["CFBundleIdentifier"] = bundleID
        entries["LSBackgroundOnly"] = true
        try PropertyListSerialization.data(fromPropertyList: entries, format: .xml, options: 0)
            .write(to: file, options: .atomic)
    }

    private func sign(_ arguments: [String]) throws {
        let output = try tools.run("/usr/bin/codesign", arguments, currentDirectory: nil, timeoutSeconds: Self.signTimeoutSeconds)
        guard output.exitStatus == 0 else {
            throw CommandLineError.internalFailure(
                "codesign \(arguments.joined(separator: " ")) failed: \(String(decoding: output.standardError, as: UTF8.self))")
        }
    }

    // MARK: Starting

    func start(_ app: SessionApp, files: SessionFiles, fixture: String?, log: (String) -> Void) throws -> any LiveCopyProcess {
        try proveWatchdogOnce(app, files: files, fixture: fixture, log: log)
        try proveBlock(app, files: files, fixture: fixture, log: log)

        let copy = try spawn(
            app, fifo: files.liveRequestFIFO, replies: files.liveReplyFile, errors: files.liveHarnessLog, fixture: fixture,
            proof: nil)
        do {
            let pipe = LiveCopyPipe(files: files)
            let response = try pipe.exchange(.hello, timeoutSeconds: Self.windowTimeoutSeconds)
            guard response.exitCode == 0 else {
                throw CommandLineError.internalFailure(response.message ?? "The hidden copy opened no window")
            }
            return copy
        } catch {
            log("The hidden copy did not start: \(Self.tail(of: files.liveHarnessLog))")
            copy.stop(log: log)
            throw error
        }
    }

    private func proveWatchdogOnce(_ app: SessionApp, files: SessionFiles, fixture: String?, log: (String) -> Void) throws {
        let digest = SHA256.hash(data: try Data(contentsOf: harness)).map { String(format: "%02x", $0) }.joined()
        let marker = provenDirectory.appending(path: "watchdog-proven-\(digest)")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        let result = try runProof("guard", app, files: files, fixture: fixture)
        guard LiveCopy.isWatchdogProven(log: result.log, exitStatus: result.exitStatus) else {
            throw CommandLineError.internalFailure(
                "The harness watchdog did not end a visible window (\(result.exitStatus)): \(Self.tail(of: result.logFile))")
        }
        try FileManager.default.createDirectory(at: provenDirectory, withIntermediateDirectories: true)
        try Data().write(to: marker)
        log("Proved the watchdog of this harness build")
    }

    private func proveBlock(_ app: SessionApp, files: SessionFiles, fixture: String?, log: (String) -> Void) throws {
        let result = try runProof("block", app, files: files, fixture: fixture)
        if let problem = LiveCopy.findBlockProofProblem(log: result.log, exitStatus: result.exitStatus) {
            throw CommandLineError.internalFailure(
                "No copy started, because the harness is not proven to hide this build: \(problem). "
                    + Self.tail(of: result.logFile))
        }
        log("Proved that the harness hides this build")
    }

    private func runProof(
        _ mode: String, _ app: SessionApp, files: SessionFiles, fixture: String?
    ) throws -> (log: String, logFile: URL, exitStatus: String) {
        let inFolder = { (name: String) in files.internalDirectory.appending(path: "proof-\(mode).\(name)") }
        let logFile = inFolder("log")
        let copy = try spawn(
            app, fifo: inFolder("fifo"), replies: inFolder("replies"), errors: logFile, fixture: fixture, proof: mode)
        // The app's own window has to be up, so that a child window is tried on it.
        let request = try DriverJSON.encode(LiveRequest(id: "proof", command: .hello))
        copy.writeLine(request)
        let exitStatus = copy.waitForExit(seconds: Self.proofTimeoutSeconds) ?? "no exit"
        copy.stop(log: { _ in })
        let log = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
        return (log, logFile, exitStatus)
    }

    private func spawn(
        _ app: SessionApp, fifo: URL, replies: URL, errors: URL, fixture: String?, proof: String?
    ) throws -> SpawnedCopy {
        guard mkfifo(fifo.path, 0o600) == 0 else {
            throw CommandLineError.internalFailure("Cannot create the pipe \(fifo.path): \(String(cString: strerror(errno)))")
        }
        // A reader of our own for the moment it takes to open the writer and to start the copy, so that neither blocks.
        let reader = open(fifo.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        defer { if reader >= 0 { close(reader) } }
        let writer = open(fifo.path, O_WRONLY | O_CLOEXEC)
        guard reader >= 0, writer >= 0 else {
            throw CommandLineError.internalFailure("Cannot open the pipe \(fifo.path): \(String(cString: strerror(errno)))")
        }

        // What the app answers and logs holds its text, so only this user may read it.
        for file in [replies, errors] {
            guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
            else { throw CommandLineError.internalFailure("Cannot create \(file.path)") }
        }

        let limitSeconds = Int(SessionLimits.Timeouts.of(.live).durationSeconds + Self.harnessLimitMarginSeconds)
        var environment = try DetachedProcess.makeEnvironment()
        environment += ["HARNESS=1", "DYLD_INSERT_LIBRARIES=\(harness.path)", "HARNESS_LIMIT=\(limitSeconds)"]
        if let proof { environment.append("HARNESS_PROVE_VISIBLE=\(proof)") }
        let binary = URL(filePath: app.path).appending(path: "Contents/MacOS/\(app.executableName)").path
        do {
            let processID = try DetachedProcess.spawn(
                executablePath: binary, arguments: [binary] + LiveCopy.launchArguments(fixture: fixture),
                environment: environment, logPath: replies.path, standardInputPath: fifo.path,
                standardErrorPath: errors.path)
            return SpawnedCopy(processID: processID, writer: writer)
        } catch {
            close(writer)
            throw error
        }
    }

    /// The last lines the harness wrote, without the watchdog's heartbeat.
    static func tail(of log: URL) -> String {
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        let lines = text.split(separator: "\n").filter { !$0.contains("beat samples") && !$0.contains("drag blocked") }
        return lines.suffix(6).joined(separator: " | ")
    }
}

/// A child process of this one, and the write end of the pipe that is its standard input.
private final class SpawnedCopy: LiveCopyProcess {
    private static let quitWaitSeconds: TimeInterval = 5

    let processID: Int32
    private var writer: Int32?
    private var exit: String?

    init(processID: Int32, writer: Int32) {
        self.processID = processID
        self.writer = writer
    }

    func writeLine(_ line: Data) {
        guard let writer else { return }
        let bytes = line + [UInt8(ascii: "\n")]
        _ = bytes.withUnsafeBytes { write(writer, $0.baseAddress!, $0.count) }
    }

    func findExit() -> String? {
        if let exit { return exit }
        var status: Int32 = 0
        guard waitpid(processID, &status, WNOHANG) == processID else { return nil }
        let signalNumber = status & 0x7f
        exit = signalNumber == 0 ? "exit \((status >> 8) & 0xff)" : "signal \(signalNumber)"
        return exit
    }

    func waitForExit(seconds: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(seconds)
        while findExit() == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        return findExit()
    }

    func stop(log: (String) -> Void) {
        if let writer { close(writer) }
        writer = nil
        guard waitForExit(seconds: Self.quitWaitSeconds) == nil else { return }
        // Still our unreaped child, so the pid cannot belong to another process.
        kill(processID, SIGKILL)
        log("Killed the hidden copy, pid \(processID), which did not end when its pipe closed")
        _ = waitForExit(seconds: Self.quitWaitSeconds)
    }
}
