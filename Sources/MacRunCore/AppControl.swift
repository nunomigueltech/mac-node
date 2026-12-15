import Foundation

/// Starts and stops the app under test: through `macui` on macOS, through `simctl` on the session's own
/// simulator copy on iOS. The session keeper and the `ui` actions share it.
/// `macui` and the AXe payload sit beside mac-run's real executable, never on PATH.
struct AppControl {
    static let macLaunchTimeoutSeconds: TimeInterval = 30
    static let macTerminateTimeoutSeconds: TimeInterval = 15
    static let axeVersionTimeoutSeconds: TimeInterval = 20
    private static let standardErrorTailLength = 500

    private let tools: any ToolRunning
    private let executableDirectory: URL
    private let simulatorPool: SimulatorPool

    init(tools: any ToolRunning, executableDirectory: URL, simulatorPool: SimulatorPool) {
        self.tools = tools
        self.executableDirectory = executableDirectory
        self.simulatorPool = simulatorPool
    }

    private var macUIPath: String { executableDirectory.appending(path: "macui").path }
    private var axePath: String { executableDirectory.appending(path: "AXe/axe").path }

    // MARK: macOS

    /// Launches the app with its data under `homeDirectory` and its output in `outputLog`. Returns its pid.
    func launchMacApp(_ app: SessionApp, homeDirectory: URL, outputLog: URL, arguments: [String]) throws -> Int32 {
        try FileManager.default.createDirectory(at: homeDirectory, withIntermediateDirectories: true)
        let launchArguments =
            ["launch", "--app", app.path, "--home", homeDirectory.path, "--output-log", outputLog.path]
            + arguments.flatMap { ["--arg", $0] }
        let output = try runMacUI(launchArguments, timeoutSeconds: Self.macLaunchTimeoutSeconds)
        guard let launched = try? JSONDecoder().decode(MacUILaunchResult.self, from: output),
            launched.bundleID == app.bundleID
        else {
            let printed = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw CommandLineError.internalFailure(
                "macui launch did not report a running \(app.bundleID): \(String(printed.prefix(Self.standardErrorTailLength)))"
            )
        }
        return launched.pid
    }

    /// Terminates the app recorded in the session. macui checks the process identity again, so a pid that
    /// was reused by another program is refused (`CommandLineError.refused`). Does nothing without a pid.
    func terminateMacApp(_ app: SessionApp) throws {
        guard app.pid != nil else { return }
        try runMacUI(["terminate"] + macUITargetArguments(for: app), timeoutSeconds: Self.macTerminateTimeoutSeconds)
    }

    /// `--pid --bundle-id --app-path`, which every target-bound macui command needs. They always come
    /// from the session's state, never from a client option.
    func macUITargetArguments(for app: SessionApp) throws -> [String] {
        guard let pid = app.pid else {
            throw CommandLineError.invalidInput("The app of this session is not running; launch it first")
        }
        return ["--pid", String(pid), "--bundle-id", app.bundleID, "--app-path", app.path]
    }

    /// Runs macui and returns its standard output. Its exit codes become mac-run's: 65 invalid input or
    /// element not found, 77 refused; 69 (a missing permission) and the rest are internal failures.
    @discardableResult
    func runMacUI(_ arguments: [String], timeoutSeconds: TimeInterval) throws -> Data {
        let output = try tools.run(macUIPath, arguments, currentDirectory: nil, timeoutSeconds: timeoutSeconds)
        guard output.exitStatus == 0 else {
            let message = String(decoding: output.standardError, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw Self.makeError(
                forMacUIExitStatus: output.exitStatus, message: String(message.suffix(Self.standardErrorTailLength)))
        }
        return output.standardOutput
    }

    static func makeError(forMacUIExitStatus exitStatus: Int32, message: String) -> CommandLineError {
        let detail = message.isEmpty ? "no message" : message
        switch exitStatus {
        case 65: return .invalidInput(detail)
        case 77: return .refused(detail)
        case 69:
            return .internalFailure(
                "macui lacks a permission (Accessibility or Screen Recording): \(detail). "
                    + "Grant it to macui in System Settings, then check 'macui permissions'.")
        default: return .internalFailure("macui failed with exit status \(exitStatus): \(detail)")
        }
    }

    // MARK: iOS

    /// The pinned AXe must be installed beside mac-run: anything else is not what the actions were written for.
    func requireInstalledAXe() throws {
        let output: ProcessOutput
        do {
            output = try tools.run(
                axePath, ["--version"], currentDirectory: nil, timeoutSeconds: Self.axeVersionTimeoutSeconds)
        } catch {
            throw CommandLineError.internalFailure("Cannot run AXe at \(axePath): \(describeForUser(error))")
        }
        let printed = String(decoding: output.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // AXe 2.2.0 prints "v2.2.0".
        let versions = printed.split(whereSeparator: \.isWhitespace)
            .map { $0.hasPrefix("v") ? String($0.dropFirst()) : String($0) }
        guard output.exitStatus == 0, versions.contains(AXePin.version) else {
            throw CommandLineError.internalFailure(
                "AXe at \(axePath) printed \"\(String(printed.prefix(Self.standardErrorTailLength)))\" "
                    + "(exit status \(output.exitStatus)), expected version \(AXePin.version)")
        }
    }

    /// Runs AXe and returns the `result` of its JSON envelope, nil when it has none.
    @discardableResult
    func runAXe(_ arguments: [String], timeoutSeconds: TimeInterval) throws -> Data? {
        let output = try tools.run(axePath, arguments, currentDirectory: nil, timeoutSeconds: timeoutSeconds)
        return try AXeEnvelope.readResult(of: output)
    }

    func runSimctl(_ arguments: [String]) throws {
        try simulatorPool.simctl(arguments)
    }

    /// Wipes the simulator copy's data; see `SimulatorPool.erase`.
    func eraseSimulator(_ simulator: PooledSimulator) throws {
        try simulatorPool.erase(simulator)
    }

    func installIOSApp(_ app: SessionApp, on simulator: PooledSimulator) throws {
        try simulatorPool.simctl(["install", simulator.udid, app.path])
    }

    /// Launches the app, ending a running instance first, with its stdout and stderr in `outputLog` and
    /// os_log mirrored to stderr.
    func launchIOSApp(_ app: SessionApp, on simulator: PooledSimulator, outputLog: URL, arguments: [String]) throws {
        try simulatorPool.simctl(
            ["launch", "--terminate-running-process", "--stdout=\(outputLog.path)", "--stderr=\(outputLog.path)",
                simulator.udid, app.bundleID] + arguments,
            environment: ["SIMCTL_CHILD_OS_ACTIVITY_DT_MODE": "YES"])
    }
}

private struct MacUILaunchResult: Decodable {
    let pid: Int32
    let bundleID: String

    private enum CodingKeys: String, CodingKey {
        case pid
        case bundleID = "bundle_id"
    }
}
