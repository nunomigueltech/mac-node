import Foundation
import LiveCopyCore
import XCDriverCore

/// What one start of a copy gets, which can differ from the start before it.
struct LiveCopySettings: Sendable {
    var arguments: [String]
    /// The harness empties the copy's own preferences before the app reads them.
    var emptiesPreferences: Bool
    /// The system look the session set; nil leaves the copy as it starts, which is light.
    var systemAppearance: AppearanceMode?
    /// What the proofs covered: the harness draws its own menus.
    var drawsMenuStandIns = false
    var isKeyboardNavigationOn = false
}

/// What a live session needs from the Mac to run the hidden copy of its app. Tests replace it so nothing starts.
protocol LiveCopyHosting: Sendable {
    func requireInstalledHarness(for app: SessionApp) throws
    /// Gives the copied app its own bundle id and keeps it off the Dock, and signs it again.
    func prepare(_ app: SessionApp, bundleID: String) throws -> SessionApp
    /// Proves that the harness keeps this build invisible; throws when it is not proven. The proofs' files go to `files`.
    /// Failed menus do not throw: copies then draw stand-ins.
    func prove(_ app: SessionApp, files: SessionFiles, fixture: String?, log: (String) -> Void) throws -> ProofOutcome
    /// Proves that Tab reaches buttons in a copy with keyboard navigation on; throws when it does not, or when that
    /// could not be checked. Only at the session's first start does the proof empty the copy's preferences; later it
    /// keeps them and has less time, because a caller waits. Once `isAbandoned` answers yes, the proof ends.
    /// Returns whether a proof ran: a recorded pass needs none.
    func proveKeyboardNavigation(
        _ app: SessionApp, files: SessionFiles, fixture: String?, isFirstStart: Bool, log: (String) -> Void,
        isAbandoned: () -> Bool
    ) throws -> Bool
    /// Starts a copy of a proven app and returns once it has a window. Once `isAbandoned` answers yes, the start
    /// fails.
    func launch(
        _ app: SessionApp, files: SessionFiles, settings: LiveCopySettings, log: (String) -> Void,
        isAbandoned: () -> Bool
    ) throws -> any LiveCopyProcess
    /// Records the macOS that the proofs passed on, once a copy that started or a job's verdict carries their note.
    func recordPassedRelease() throws
}

extension SessionFiles {
    var liveRequestFIFO: URL { internalDirectory.appending(path: "requests.fifo") }
    var liveReplyFile: URL { internalDirectory.appending(path: "replies.jsonl") }
    var liveHarnessLog: URL { internalDirectory.appending(path: "harness.log") }
    var liveCopyFiles: CopyFiles { CopyFiles(requestFIFO: liveRequestFIFO, replyFile: liveReplyFile, harnessLog: liveHarnessLog) }
}

struct LiveCopy {
    /// The only app that knows the fixture and clean store arguments. Every live copy runs under its id.
    static let supportedBundleID = "com.carrelwriter"
    static let harnessFileName = "libInject.dylib"
    /// The same harness built to load into a Mac Catalyst process. Proof records are keyed by the harness's digest,
    /// so those of the two builds stay apart.
    static let catalystHarnessFileName = "libInject-catalyst.dylib"

    /// Only an app with iOS code names the device families it runs on.
    static func harnessFileName(forInfoPlist entries: [String: Any]) -> String {
        entries["UIDeviceFamily"] == nil ? harnessFileName : catalystHarnessFileName
    }

    /// Whether a build with this bundle id may run as a live app: the app, or a trial build of it.
    static func supportsLive(_ appBundleID: String) -> Bool {
        appBundleID == supportedBundleID || appBundleID.wholeMatch(of: /com\.carrelwriter\.trial\.[a-z0-9-]+/) != nil
    }

    /// One bundle id, and so one app container, for each use and slot: `.live-1` to `-8` and `.uitest-1` to `-8`,
    /// the shared slots being 5 to 8.
    static func bundleID(of appBundleID: String, for use: CopyUse, in slot: Resource) -> String {
        guard let index = use.slots.firstIndex(of: slot) else {
            preconditionFailure("A \(use.rawValue) copy cannot take \(slot.rawValue)")
        }
        return "\(appBundleID).\(use.rawValue)-\(index + 1)"
    }

    /// Why an app with these entitlements could open the owner's real library as a copy, or nil when it cannot.
    static func findEntitlementsProblem(_ entitlements: [String: Any]) -> String? {
        guard entitlements["com.apple.security.app-sandbox"] as? Bool == true else {
            return "is not sandboxed; a live app needs a signed, sandboxed Debug app"
        }
        guard entitlements["com.apple.security.application-groups"] == nil else {
            return "has app groups, which a live app would share with the installed app"
        }
        let sharing = entitlements.keys.sorted().first { key in
            sharingEntitlementPrefixes.contains(where: key.hasPrefix) && !isAddedForTesting(key, entitlements[key])
        }
        if let sharing {
            return "has the entitlement \(sharing), which reaches outside the copy's own container"
        }
        return nil
    }

    private static let sharingEntitlementPrefixes = [
        "com.apple.security.temporary-exception.", "keychain-access-groups", "com.apple.developer.icloud-",
        "com.apple.developer.ubiquity-",
    ]

    /// The exceptions that Xcode itself adds to an app it builds for testing, which `mac_test` jobs and `hidden-ui`
    /// copies are.
    private static let testingExceptions: [String: Set<String>] = [
        "com.apple.security.temporary-exception.files.absolute-path.read-only": ["/"],
        "com.apple.security.temporary-exception.mach-lookup.global-name": [
            "com.apple.testmanagerd", "com.apple.dt.testmanagerd.runner", "com.apple.coresymbolicationd",
        ],
    ]

    private static func isAddedForTesting(_ key: String, _ value: Any?) -> Bool {
        guard let added = testingExceptions[key], let values = value as? [String] else { return false }
        return added.isSuperset(of: values)
    }

    /// Why the log of the block proof does not show that the harness keeps this build invisible, or nil when it does.
    /// An exit status alone says nothing: a harness that blocked nothing also ends well.
    static func findBlockProofProblem(log: String, exitStatus: String, isCatalyst: Bool = false) -> String? {
        let lines = log.split(separator: "\n")
        let verdict = lines.last { $0.hasPrefix("HARNESS PROVE block alive") }
        let appWindow = lines.first { $0.hasPrefix("HARNESS PROVE block appWindow class=") }
        let databasePrefix = "HARNESS PROVE block database "
        let databases = lines.filter { $0.hasPrefix(databasePrefix) }
        let outsideDatabase = databases.first { !$0.hasPrefix(databasePrefix + "temporary=true ") }
        let outsidePath = outsideDatabase?.split(separator: "path=", maxSplits: 1).last.map(String.init) ?? ""
        let checks: [(Bool, String)] = [
            (exitStatus == Self.proofPassedExit, "the proof copy ended with \(exitStatus)"),
            (verdict?.contains("onScreenInServer=false") == true, "a window of an unknown class reached the screen"),
            (log.contains("window class=Inject.UnknownProofPanel NEVER ORDERED IN"), "the unknown panel was not refused"),
            (log.contains("window class=Inject.UnknownProofWindow NEVER ORDERED IN"), "the unknown window was not refused"),
            // A Mac Catalyst app's windows have ordering methods of their own.
            (!isCatalyst || log.contains("window class=UnknownProofRelative NEVER ORDERED IN"),
                "an unknown subclass of the app's window class was not tried or not refused"),
            (log.contains("shown-transparent"), "no window of the app was shown"),
            // Without the app's own window in the window server, an empty window list would pass every check.
            (appWindow?.contains("visible=true onScreenInServer=true") == true, "the app's own window was not on screen"),
            (log.contains("childAdded parent=") && !log.contains("childAdded parent=none"), "no child window was tried"),
            // A build that ignores the empty store argument would open the data kept in its container.
            (!databases.isEmpty, "the app opened no database, so where it keeps its data is not known"),
            (outsideDatabase == nil, "the app opened a database outside its temporary folder: \(outsidePath)"),
        ]
        return checks.first { !$0.0 }?.1
    }

    /// The watchdog proof shows one small window past the block; the guard must end the process for it.
    static func isWatchdogProven(log: String, exitStatus: String) -> Bool {
        exitStatus == "exit 97" && log.contains("FIRED visible-window")
    }

    /// What the log of the menu proof shows. Its words end up in messages to agents, and the app writes to the same
    /// log, so a failure is a fixed kind and names of `MenuParts` only. A failure is a proof that began to present
    /// the test menu and did not pass; any other end says nothing about the menus.
    static func readMenuProof(log: String, exitStatus: String) -> MenuProofResult {
        let lines = log.split(separator: "\n")
        let prefix = "HARNESS PROVE menu "
        if exitStatus == proofPassedExit, lines.contains(Substring(prefix + "passed")) { return .passed }
        if exitStatus == proofOutOfMemoryExit { return .unfinished("the copy ran out of memory") }
        if !lines.contains(Substring(prefix + "presenting")) {
            return .unfinished(
                lines.contains { $0.hasPrefix(prefix + "skipped") }
                    ? "the app had no window" : "the copy ended with \(exitStatus) before it presented a menu")
        }
        let failed = lines.last { $0.hasPrefix(prefix + "failed: ") } ?? ""
        let parts = MenuParts.names.filter { failed.contains($0) }
        if !parts.isEmpty { return .failed("missing or failing: \(parts.joined(separator: ", "))") }
        if log.contains("FIRED visible-window") || failed.contains("came on screen") {
            return .failed("a window of the test menu reached the screen")
        }
        if exitStatus == proofNoExit { return .failed("the check hung while it presented the test menu") }
        return .failed("presenting the test menu failed")
    }

    enum MenuProofResult: Equatable {
        case passed
        case failed(String)
        case unfinished(String)
    }

    /// What the log of the keyboard proof shows. Only a verdict of the harness says that Tab does not reach buttons;
    /// any other end says why that could not be checked.
    static func readKeyboardProof(log: String, exitStatus: String) -> KeyboardProofResult {
        let lines = log.split(separator: "\n")
        let prefix = "HARNESS PROVE keyboard "
        if exitStatus == proofPassedExit, lines.contains(Substring(prefix + "passed")) { return .passed }
        let problem = KeyboardNavigation.Problem.allCases.first {
            lines.contains(Substring(prefix + "failed: " + $0.rawValue))
        }
        if let problem { return .failed(problem) }
        if exitStatus == proofOutOfMemoryExit { return .unfinished("the copy ran out of memory") }
        if lines.contains(Substring(prefix + "skipped: no window")) { return .unfinished("the app had no window") }
        if exitStatus == proofNoExit { return .unfinished("the check did not end in time") }
        return .unfinished("the copy ended with \(exitStatus) before the check finished")
    }

    enum KeyboardProofResult: Equatable {
        case passed
        case failed(KeyboardNavigation.Problem)
        case unfinished(String)
    }

    static let proofNoExit = "no exit"
    private static let proofOutOfMemoryExit = "exit 92"
    private static let proofPassedExit = "exit 0"
}

/// The real host: the harness beside `mac-run`, `codesign`, and copies started by the session keeper.
struct LiveCopyHost: LiveCopyHosting {
    private static let signTimeoutSeconds: TimeInterval = 120
    private static let proofTimeoutSeconds: TimeInterval = 60
    /// With the quit before it and the end of the proof's copy, well within what the `ui launch` caller waits.
    private static let relaunchProofTimeoutSeconds: TimeInterval = 20
    /// The harness ends a copy by itself after the session's longest life and this margin.
    private static let harnessLimitMarginSeconds: TimeInterval = 300

    let tools: any ToolRunning
    let executableDirectory: URL
    /// Holds what the proofs found (see `ProofRecords`).
    let provenDirectory: URL

    private func harness(for app: SessionApp) throws -> URL {
        let entries = try readInfoPlist(of: URL(filePath: app.path))
        return executableDirectory.appending(path: LiveCopy.harnessFileName(forInfoPlist: entries))
    }

    func requireInstalledHarness(for app: SessionApp) throws {
        let harness = try harness(for: app)
        guard FileManager.default.fileExists(atPath: harness.path) else {
            throw CommandLineError.internalFailure("Live apps need \(harness.path), which is not installed")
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

    private func readInfoPlist(of app: URL) throws -> [String: Any] {
        let file = BuiltAppLocation.infoPlistURL(ofApp: app, platform: .macos)
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil)
        guard let entries = plist as? [String: Any] else {
            throw CommandLineError.internalFailure("\(file.path) is not a dictionary")
        }
        return entries
    }

    private func editInfoPlist(of app: URL, bundleID: String) throws {
        let file = BuiltAppLocation.infoPlistURL(ofApp: app, platform: .macos)
        var entries = try readInfoPlist(of: app)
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

    func launch(
        _ app: SessionApp, files: SessionFiles, settings: LiveCopySettings, log: (String) -> Void,
        isAbandoned: () -> Bool
    ) throws -> any LiveCopyProcess {
        do {
            return try makeLaunch(app, settings: settings)
                .startAndAwaitWindow(files: files.liveCopyFiles, log: log, isAbandoned: isAbandoned)
        } catch let error as LiveCopyError {
            throw LiveCopyHost.explainStartError(error, on: .current)
        }
    }

    /// The harness answers the start of a copy that should have keyboard navigation on, but does not, with a fixed text.
    static func explainStartError(_ error: LiveCopyError, on macOS: MacOSRelease) -> LiveCopyError {
        guard error.description == KeyboardNavigation.Problem.offInAppKit.rawValue else { return error }
        return LiveCopyError(KeyboardNavigation.describeFailure(.offInAppKit, on: macOS))
    }

    func proveKeyboardNavigation(
        _ app: SessionApp, files: SessionFiles, fixture: String?, isFirstStart: Bool, log: (String) -> Void,
        isAbandoned: () -> Bool
    ) throws -> Bool {
        let records = try readProofRecords(harness: harness(for: app))
        guard !records.isKeyboardNavigationProven else { return false }
        // The menu hooks have nothing to do with it, so the proof leaves them out.
        let result = try runProof(
            "keyboard", app, files: files, fixture: fixture, drawsMenuStandIns: true, isKeyboardNavigationOn: true,
            emptiesPreferences: isFirstStart,
            timeoutSeconds: isFirstStart ? Self.proofTimeoutSeconds : Self.relaunchProofTimeoutSeconds,
            isAbandoned: isAbandoned)
        let verdict = LiveCopy.readKeyboardProof(log: result.log, exitStatus: result.exitStatus)
        if verdict != .passed {
            log("The keyboard navigation check did not pass (\(result.exitStatus)): \(CopyLaunch.tail(of: result.logFile))")
        }
        switch verdict {
        case .passed: break
        case .failed(let problem): throw LiveCopyError(KeyboardNavigation.describeFailure(problem, on: records.macOS))
        case .unfinished(let reason): throw LiveCopyError(KeyboardNavigation.describeUncheckedStart(reason))
        }
        try records.recordKeyboardNavigationProof()
        log("Proved that Tab reaches buttons with keyboard navigation on macOS \(records.macOS)")
        return true
    }

    func prove(_ app: SessionApp, files: SessionFiles, fixture: String?, log: (String) -> Void) throws -> ProofOutcome {
        let records = try readProofRecords(harness: harness(for: app))
        try proveWatchdogOnce(
            app, records: records, files: files, fixture: fixture, drawsMenuStandIns: records.drawsMenuStandIns,
            log: log)
        return try records.proveSetup(
            block: { drawsMenuStandIns in
                try proveBlock(
                    app, records: records, files: files, fixture: fixture, drawsMenuStandIns: drawsMenuStandIns,
                    log: log)
            },
            menus: { try proveMenus(app, records: records, files: files, fixture: fixture, log: log) })
    }

    /// The record of the passed macOS is one for both harness builds.
    func recordPassedRelease() throws {
        let native = executableDirectory.appending(path: LiveCopy.harnessFileName)
        try readProofRecords(harness: native).recordPassedRelease()
    }

    private func readProofRecords(harness: URL) throws -> ProofRecords {
        try ProofRecords(directory: provenDirectory, harness: harness)
    }

    private func makeLaunch(_ app: SessionApp, settings: LiveCopySettings, proof: String? = nil) throws -> CopyLaunch {
        CopyLaunch(
            executable: URL(filePath: app.path).appending(path: "Contents/MacOS/\(app.executableName)"),
            arguments: settings.arguments, harness: try harness(for: app),
            limitSeconds: Int(SessionLimits.Timeouts.of(.live).durationSeconds + Self.harnessLimitMarginSeconds),
            proof: proof, emptiesPreferences: settings.emptiesPreferences,
            drawsMenuStandIns: settings.drawsMenuStandIns, systemAppearance: settings.systemAppearance,
            isKeyboardNavigationOn: settings.isKeyboardNavigationOn)
    }

    private func proveWatchdogOnce(
        _ app: SessionApp, records: ProofRecords, files: SessionFiles, fixture: String?, drawsMenuStandIns: Bool,
        log: (String) -> Void
    ) throws {
        guard !records.isWatchdogProven else { return }
        let result = try runProof(
            "guard", app, files: files, fixture: fixture, drawsMenuStandIns: drawsMenuStandIns)
        guard LiveCopy.isWatchdogProven(log: result.log, exitStatus: result.exitStatus) else {
            throw CommandLineError.internalFailure(
                "The harness watchdog did not end a visible window (\(result.exitStatus)).\(records.changeSinceLastPass) "
                    + CopyLaunch.tail(of: result.logFile))
        }
        try records.recordWatchdogProof()
        log("Proved the watchdog of this harness build on macOS \(records.macOS)")
    }

    private func proveBlock(
        _ app: SessionApp, records: ProofRecords, files: SessionFiles, fixture: String?, drawsMenuStandIns: Bool,
        log: (String) -> Void
    ) throws {
        let result = try runProof(
            "block", app, files: files, fixture: fixture, drawsMenuStandIns: drawsMenuStandIns)
        let isCatalyst = try harness(for: app).lastPathComponent == LiveCopy.catalystHarnessFileName
        if let problem = LiveCopy.findBlockProofProblem(
            log: result.log, exitStatus: result.exitStatus, isCatalyst: isCatalyst)
        {
            throw CommandLineError.internalFailure(
                "No copy started, because the harness is not proven to hide this build: \(problem)."
                    + "\(records.changeSinceLastPass) " + CopyLaunch.tail(of: result.logFile))
        }
        log("Proved that the harness hides this build")
    }

    /// Once for each harness build and macOS build, also when it fails: a part that hangs or flashes must not do so
    /// at every start. A proof that found nothing out is not recorded, and returns why.
    private func proveMenus(
        _ app: SessionApp, records: ProofRecords, files: SessionFiles, fixture: String?, log: (String) -> Void
    ) throws -> String? {
        let result = try runProof("menu", app, files: files, fixture: fixture, drawsMenuStandIns: false)
        switch LiveCopy.readMenuProof(log: result.log, exitStatus: result.exitStatus) {
        case .passed:
            try records.recordMenuProof(problem: nil)
            log("Proved the menus of this macOS")
        case .failed(let problem):
            try records.recordMenuProof(problem: problem)
            log("The menu check failed, so menus are stand-ins: \(problem). \(CopyLaunch.tail(of: result.logFile))")
        case .unfinished(let reason):
            log("The menu check did not finish: \(reason). \(CopyLaunch.tail(of: result.logFile))")
            return reason
        }
        return nil
    }

    private func runProof(
        _ mode: String, _ app: SessionApp, files: SessionFiles, fixture: String?, drawsMenuStandIns: Bool,
        isKeyboardNavigationOn: Bool = false, emptiesPreferences: Bool = true,
        timeoutSeconds: TimeInterval = LiveCopyHost.proofTimeoutSeconds, isAbandoned: () -> Bool = { false }
    ) throws -> (log: String, logFile: URL, exitStatus: String) {
        let inFolder = { (name: String) in files.internalDirectory.appending(path: "proof-\(mode).\(name)") }
        let logFile = inFolder("log")
        let proofFiles = CopyFiles(requestFIFO: inFolder("fifo"), replyFile: inFolder("replies"), harnessLog: logFile)
        // The proofs of a session's first start empty the preferences, so no copy of it reads what an earlier
        // session left.
        let settings = LiveCopySettings(
            arguments: CopyLaunch.arguments(fixture: fixture), emptiesPreferences: emptiesPreferences,
            drawsMenuStandIns: drawsMenuStandIns, isKeyboardNavigationOn: isKeyboardNavigationOn)
        let launch = try makeLaunch(app, settings: settings, proof: mode)
        let copy = try launch.spawn(files: proofFiles)
        // The app's own window has to be up, so that a child window is tried on it.
        let request = try DriverJSON.encode(LiveRequest(id: "proof", command: .hello))
        copy.writeLine(request)
        let exitStatus = copy.waitForExit(seconds: timeoutSeconds, isAbandoned: isAbandoned) ?? LiveCopy.proofNoExit
        copy.stop(log: { _ in })
        let written = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
        return (CopyEnd.lines(ofLastCopyIn: written).joined(separator: "\n"), logFile, exitStatus)
    }
}
