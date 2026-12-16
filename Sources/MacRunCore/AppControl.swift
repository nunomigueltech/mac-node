import Foundation
import UICore

/// Starts and stops the app under test: through `macui` on macOS, through `simctl` on the session's own
/// simulator copy on iOS. The session keeper and the `ui` actions share it.
/// `macui` and the AXe payload sit beside mac-run's real executable, never on PATH.
struct AppControl {
    static let macLaunchTimeoutSeconds: TimeInterval = 30
    static let macTerminateTimeoutSeconds: TimeInterval = 15
    static let macCopyTimeoutSeconds: TimeInterval = 120
    static let axeVersionTimeoutSeconds: TimeInterval = 20
    /// After a launch the app is polled for until it is the frontmost app on iOS, or has a window on screen on
    /// macOS, so the first screenshot shows it.
    static let frontmostPollSeconds: TimeInterval = 0.5
    static let frontmostTimeoutSeconds: TimeInterval = 10
    private static let axeDescribeTimeoutSeconds: TimeInterval = 20
    private static let standardErrorTailLength = 500

    private let tools: any ToolRunning
    private let executableDirectory: URL
    private let simulatorPool: SimulatorPool
    private let desktop: DesktopPreparation
    private let now: @Sendable () -> Date
    private let pause: @Sendable (TimeInterval) -> Void

    init(
        tools: any ToolRunning, executableDirectory: URL, simulatorPool: SimulatorPool,
        desktop: DesktopPreparation,
        now: @escaping @Sendable () -> Date = { Date() },
        pause: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) {
        self.tools = tools
        self.executableDirectory = executableDirectory
        self.simulatorPool = simulatorPool
        self.desktop = desktop
        self.now = now
        self.pause = pause
    }

    private var macUIPath: String { executableDirectory.appending(path: "macui").path }
    private var axePath: String { executableDirectory.appending(path: "AXe/axe").path }

    // MARK: macOS

    /// Copies the app to `destination` with the rsync the test stage uses, replacing what is there, and
    /// returns the app as it is recorded for the copy. The caller runs with the Full Disk Access that
    /// `macui` lacks, so it is the one to read the app from the build volume.
    func copyMacApp(_ app: SessionApp, to destination: URL) throws -> SessionApp {
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let output = try tools.run(
            homebrewRsyncPath, ["-a", "--delete", app.path + "/", destination.path + "/"], currentDirectory: nil,
            timeoutSeconds: Self.macCopyTimeoutSeconds)
        guard output.exitStatus == 0 else {
            let message = String(decoding: output.standardError, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw CommandLineError.internalFailure(
                "Cannot copy the app \(app.path) to \(destination.path): rsync exited with status "
                    + "\(output.exitStatus): \(String(message.suffix(Self.standardErrorTailLength)))")
        }
        var copy = app
        copy.path = destination.path
        return copy
    }

    /// Launches the app with its data under `homeDirectory` and its output in `outputLog`. Fails without launching
    /// while a system dialog is on screen. Returns its pid once
    /// the other apps are hidden, the app is in front and it has a window on screen, or after
    /// `frontmostTimeoutSeconds` with a line to `log`.
    func launchMacApp(
        _ app: SessionApp, homeDirectory: URL, outputLog: URL, arguments: [String], log: (String) -> Void
    ) throws -> Int32 {
        try desktop.requireNoSystemDialog()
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
        desktop.hideOtherApps(except: app.bundleID, log: log)
        desktop.activateApp(launched.pid)
        waitUntilMacAppHasWindow(app, pid: launched.pid, log: log)
        return launched.pid
    }

    private func waitUntilMacAppHasWindow(_ app: SessionApp, pid: Int32, log: (String) -> Void) {
        var launchedApp = app
        launchedApp.pid = pid
        let deadline = now().addingTimeInterval(Self.frontmostTimeoutSeconds)
        while true {
            do {
                guard try !hasWindowOnScreen(launchedApp) else { return }
            } catch {
                log("Could not check whether \(app.bundleID) has a window: \(describeForUser(error)); continuing")
                return
            }
            guard now() < deadline else {
                log("\(app.bundleID) had no window on screen after \(Int(Self.frontmostTimeoutSeconds)) s; continuing")
                return
            }
            pause(Self.frontmostPollSeconds)
        }
    }

    private func hasWindowOnScreen(_ app: SessionApp) throws -> Bool {
        let output = try runMacUI(
            ["tree", "--max-depth", "1"] + macUITargetArguments(for: app), timeoutSeconds: MacUIDriver.toolTimeoutSeconds)
        return try JSONDecoder().decode(TreeOutput.self, from: output).window != nil
    }

    /// Terminates the app recorded in the session. macui checks the process identity again, so a pid that
    /// was reused by another program is refused (`CommandLineError.refused`). Does nothing without a pid.
    func terminateMacApp(_ app: SessionApp) throws {
        guard app.pid != nil else { return }
        try runMacUI(["terminate"] + macUITargetArguments(for: app), timeoutSeconds: Self.macTerminateTimeoutSeconds)
    }

    func stopLeftoversInStage(root: URL, log: (String) -> Void) {
        desktop.stopLeftoversInStage(root: root, log: log)
    }

    /// Stops every process running from `directory`.
    func stopProcesses(inside directory: URL, log: (String) -> Void) {
        desktop.stopProcesses(inside: directory, log: log)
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
            throw makeError(
                forMacUIExitStatus: output.exitStatus, message: String(message.suffix(Self.standardErrorTailLength)))
        }
        return output.standardOutput
    }

    /// A missing permission (69) carries macui's first line, which names it, and the owner step to fix it.
    func makeError(forMacUIExitStatus exitStatus: Int32, message: String) -> CommandLineError {
        let detail = message.isEmpty ? "no message" : message
        switch exitStatus {
        case 65: return .invalidInput(detail)
        case 77: return .refused(detail)
        case 69:
            let firstLine = detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? detail
            return .internalFailure("\(firstLine); " + MacUIGrants.ownerStep(macui: macUIPath))
        default: return .internalFailure("macui failed with exit status \(exitStatus): \(detail)")
        }
    }

    /// A macOS session needs both privacy grants for every action, and `macui launch` works without them, so a
    /// missing grant is refused here, before the desktop is taken, instead of failing each action later.
    func requireMacUIPermissions() throws {
        let output = try runMacUI(["permissions"], timeoutSeconds: MacUIDriver.toolTimeoutSeconds)
        let permissions = try DoctorProbe.parseMacUIPermissions(String(decoding: output, as: UTF8.self))
        let missing = permissions.missingGrantNames
        guard missing.isEmpty else {
            throw CommandLineError.internalFailure(
                "macui lacks \(missing.joined(separator: " and ")); " + MacUIGrants.ownerStep(macui: macUIPath))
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
    /// os_log mirrored to stderr. Returns once the app is the frontmost app, or after
    /// `frontmostTimeoutSeconds` with a line to `log`.
    func launchIOSApp(
        _ app: SessionApp, on simulator: PooledSimulator, outputLog: URL, arguments: [String],
        log: (String) -> Void
    ) throws {
        try simulatorPool.simctl(
            ["launch", "--terminate-running-process", "--stdout=\(outputLog.path)", "--stderr=\(outputLog.path)",
                simulator.udid, app.bundleID] + arguments,
            environment: ["SIMCTL_CHILD_OS_ACTIVITY_DT_MODE": "YES"])
        waitUntilIOSAppIsFrontmost(app, on: simulator, log: log)
    }

    /// The root element of the accessibility tree is the frontmost app; the home screen's root has a blank label.
    static func isFrontmost(root: AccessibilityNode?, appName: String) -> Bool {
        root?.label == appName
    }

    /// `CFBundleDisplayName`, else `CFBundleName`, else the executable's name, which an app is labelled with by default.
    static func readDisplayName(of app: SessionApp) -> String {
        let infoPlist = BuiltAppLocation.infoPlistURL(ofApp: URL(filePath: app.path), platform: .iosSimulator)
        let entries =
            (try? Data(contentsOf: infoPlist))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
        let names = ["CFBundleDisplayName", "CFBundleName"].compactMap { entries?[$0] as? String }
        return names.first { !$0.isEmpty } ?? app.executableName
    }

    private func waitUntilIOSAppIsFrontmost(_ app: SessionApp, on simulator: PooledSimulator, log: (String) -> Void) {
        let appName = Self.readDisplayName(of: app)
        let deadline = now().addingTimeInterval(Self.frontmostTimeoutSeconds)
        while true {
            if Self.isFrontmost(root: readIOSRootElement(on: simulator), appName: appName) { return }
            guard now() < deadline else {
                log("\(app.bundleID) was not the frontmost app after \(Int(Self.frontmostTimeoutSeconds)) s; continuing")
                return
            }
            pause(Self.frontmostPollSeconds)
        }
    }

    /// Nil while AXe cannot describe the screen yet, which counts as the app not being in front.
    private func readIOSRootElement(on simulator: PooledSimulator) -> AccessibilityNode? {
        guard let result = try? runAXe(AXeInvocation.describeUI(udid: simulator.udid), timeoutSeconds: Self.axeDescribeTimeoutSeconds)
        else { return nil }
        return (try? AXeDescribeUIShaping.shape(json: result))?.first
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

/// What the owner does so that an ad-hoc signed `macui` has its privacy grants. The wording is mirrored in
/// `install/mac.sh`, which prints it after an install.
enum MacUIGrants {
    static func ownerStep(macui: String) -> String {
        "After every install of mac-node (macui is ad-hoc signed, so macOS ties its grants to the exact build): "
            + "in System Settings › Privacy & Security, under Accessibility and under Screen Recording, remove the old macui entry first "
            + "(a stale entry for the same path silently does nothing), then add \(macui) again; "
            + "at macui's first screen capture answer Allow once on the alert \"… is requesting to bypass the system private window picker …\". "
            + "Check with 'mac-test doctor' (or 'mac-test doctor --interactive' on the Mac's console to trigger the prompts)."
    }
}
