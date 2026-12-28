import Foundation
import UICore

public enum DoctorStatus: String, Encodable, Sendable {
    case pass
    case warn
    case fail
    case skip
}

public struct DoctorCheck: Encodable, Equatable, Sendable {
    public let name: String
    public let status: DoctorStatus
    public let detail: String
    /// Empty unless the check found something to fix.
    public let fix: String

    init(name: String, status: DoctorStatus, detail: String, fix: String) {
        self.name = name
        self.status = status
        self.detail = detail
        self.fix = fix
    }

    /// Passes when there are no problems; otherwise fails if any problem fails, else warns.
    init(name: String, passDetail: String, problems: [DoctorProblem]) {
        let status: DoctorStatus =
            problems.isEmpty ? .pass : (problems.contains { $0.status == .fail } ? .fail : .warn)
        self.init(
            name: name, status: status,
            detail: problems.isEmpty ? passDetail : problems.map(\.detail).joined(separator: "; "),
            fix: Self.uniqueFixes(of: problems).joined(separator: " "))
    }

    /// Several problems often share one fix; it is printed once, in first-seen order.
    private static func uniqueFixes(of problems: [DoctorProblem]) -> [String] {
        var seenFixes: Set<String> = []
        return problems.map(\.fix).filter { !$0.isEmpty && seenFixes.insert($0).inserted }
    }

    static func skipped(name: String, detail: String) -> DoctorCheck {
        DoctorCheck(name: name, status: .skip, detail: detail, fix: "")
    }
}

struct DoctorProblem: Equatable {
    let status: DoctorStatus
    let detail: String
    let fix: String

    static func warn(_ detail: String, fix: String) -> DoctorProblem {
        DoctorProblem(status: .warn, detail: detail, fix: fix)
    }

    static func fail(_ detail: String, fix: String) -> DoctorProblem {
        DoctorProblem(status: .fail, detail: detail, fix: fix)
    }

    static func unreadable(_ error: Error) -> DoctorProblem {
        .warn("could not check: \(error)", fix: "")
    }
}

/// The JSON of `mac-run doctor`: `{"checks": [{"name", "status", "detail", "fix"}]}`.
public struct DoctorReport: Encodable, Equatable, Sendable {
    public let checks: [DoctorCheck]
}

/// The Mac half of `doctor`. Probes read the system, `DoctorEvaluation` judges what they found.
public struct Doctor: Sendable {
    let paths: MacTestPaths
    let homeDirectory: URL
    let isInteractive: Bool
    let sshdConfigPath: String

    /// With `isInteractive`, the `macui-permissions` check asks macOS to show its permission dialogs.
    public init(
        paths: MacTestPaths = .production,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        isInteractive: Bool = false,
        sshdConfigPath: String = "/etc/ssh/sshd_config"
    ) {
        self.paths = paths
        self.homeDirectory = homeDirectory
        self.isInteractive = isInteractive
        self.sshdConfigPath = sshdConfigPath
    }

    public func run() -> DoctorReport {
        DoctorReport(checks: [
            checkMacIP(), checkBuildVolume(), checkFolders(), checkConsoleUser(), checkScreenAwake(),
            checkDisplay(), checkAutomationMode(), checkWifi(), checkXcode(), checkIOSRuntime(),
            checkSimulators(), checkInstalledTools(), checkXCTestDriver(), checkMacUIPermissions(), checkXcodeDiskAccess(), checkAuthorizedKey(),
            checkSSDTemperature(), checkMacOSProofs(), checkMemoryPressure(), checkFreeDisk(), checkInternalDisk(), checkDesktop(), checkLastCleanup(), checkDrain(),
        ])
    }

    static let buildVolumePath = "/Volumes/Build"
    private static let simulatorsPath = "/Volumes/Build/sims"
    static let simulatorDevicesPath = "/Volumes/Build/sims/Devices"
    private static let installedBinPath = "/usr/local/bin"
    private static let installedLibexecPath = "/usr/local/libexec/mac-node"
    private static let installedAXePath = "\(installedLibexecPath)/AXe"
    private static let installedRrsyncPath = "\(installedLibexecPath)/rrsync"
    private static let installedXCTestDriverPath = "\(installedLibexecPath)/xcdriver"
    private static let smartctlPath = "/opt/homebrew/bin/smartctl"
    private static let probeFileName = ".doctor-probe"
    private static let wifiPortName = "Wi-Fi"

    private func gathering(_ body: () throws -> [DoctorProblem]) -> [DoctorProblem] {
        do { return try body() } catch { return [.unreadable(error)] }
    }

    private func checkMacIP() -> DoctorCheck {
        let problems = gathering {
            let wifiDevice = try DoctorProbe.readHardwarePorts().first { $0.name == Self.wifiPortName }?.device
            let interfaces = ["en0"] + (wifiDevice.map { [$0] } ?? [])
            let addresses = try interfaces.map { (interface: $0, address: try DoctorProbe.readIPv4Address(of: $0)) }
            return DoctorEvaluation.evaluateMacIP(addresses: addresses)
        }
        return DoctorCheck(name: "mac-ip", passDetail: "The Mac is at \(DoctorEvaluation.expectedMacIP)", problems: problems)
    }

    private func checkBuildVolume() -> DoctorCheck {
        let problems = gathering {
            let mount = try DoctorProbe.readMount(of: Self.buildVolumePath)
            let probeFile = paths.root.appending(path: Self.probeFileName)
            var probeFailure: String?
            do { try DoctorProbe.verifyCanCreateAndRemove(probeFile) } catch { probeFailure = "\(error)" }
            let mdutilText = try DoctorProbe.readText("/usr/bin/mdutil", ["-s", Self.buildVolumePath])
            return DoctorEvaluation.evaluateBuildVolume(
                mount: mount, probeFailure: probeFailure,
                spotlight: DoctorProbe.parseSpotlightIndexing(mdutilText))
        }
        return DoctorCheck(
            name: "build-volume", passDetail: "\(Self.buildVolumePath) is mounted, writable, owned and not indexed",
            problems: problems)
    }

    /// Whether the private macOS parts of hidden copies are proven on the macOS that runs now. Only reads.
    private func checkMacOSProofs() -> DoctorCheck {
        let directory = paths.root.appending(path: "live", directoryHint: .isDirectory)
        let current = MacOSRelease.current
        let lastPassed = ProofRecords.findLastPassedRelease(in: directory)
        let problems = gathering {
            let harness = try ExecutableLocation.currentExecutableDirectory().appending(path: LiveCopy.harnessFileName)
            let records = try ProofRecords(directory: directory, harness: harness, macOS: current)
            return DoctorEvaluation.evaluateMacOSProofs(
                current: current.description, lastPassed: lastPassed, menuProof: records.menuProof)
        }
        return DoctorCheck(
            name: "macos-proofs",
            passDetail: "macOS \(current); the checks of hidden copies last passed on \(lastPassed ?? "none yet")",
            problems: problems)
    }

    private func checkFolders() -> DoctorCheck {
        let folderNames = ["workspaces", "locks", "ci", "jobs", "sessions", "packages"]
        let folderPaths = folderNames.map { paths.root.appending(path: $0).path } + [Self.simulatorsPath]
        let entries = folderPaths.map { (path: $0, facts: DoctorProbe.readFileFacts(at: $0)) }
        let problems = DoctorEvaluation.evaluateOwnedFolders(entries, currentUserID: getuid())
        return DoctorCheck(name: "folders", passDetail: "All folders exist and are owned by \(NSUserName())", problems: problems)
    }

    private func checkConsoleUser() -> DoctorCheck {
        let problems = gathering {
            DoctorEvaluation.evaluateConsoleOwner(try DoctorProbe.readConsoleOwnerName(), expected: NSUserName())
        }
        return DoctorCheck(name: "console-user", passDetail: "\(NSUserName()) owns the console", problems: problems)
    }

    private func checkScreenAwake() -> DoctorCheck {
        let problems = gathering {
            let ioreg = try DoctorProbe.run("/usr/sbin/ioreg", ["-n", "Root", "-d1", "-a"])
            let session = try DoctorProbe.parseConsoleSession(ioregPlist: ioreg.standardOutput)
            let pmset = try DoctorProbe.readText("/usr/bin/pmset", ["-g"])
            return DoctorEvaluation.evaluateScreenAwake(
                consoleSession: session, powerSettings: DoctorProbe.parsePmsetSettings(pmset))
        }
        return DoctorCheck(name: "screen-awake", passDetail: "The screen is unlocked and neither display nor system sleeps", problems: problems)
    }

    private func checkDisplay() -> DoctorCheck {
        let problems = gathering {
            let profiler = try DoctorProbe.run("/usr/sbin/system_profiler", ["SPDisplaysDataType", "-json"])
            return DoctorEvaluation.evaluateDisplays(
                resolutions: try DoctorProbe.parseDisplayResolutions(systemProfilerJSON: profiler.standardOutput))
        }
        return DoctorCheck(name: "display", passDetail: "A display runs at 1920 x 1080", problems: problems)
    }

    private func checkAutomationMode() -> DoctorCheck {
        let problems = gathering {
            let output = try DoctorProbe.readText("/usr/bin/automationmodetool", [])
            return DoctorEvaluation.evaluateAutomationMode(DoctorProbe.parseAutomationMode(output))
        }
        return DoctorCheck(name: "automation-mode", passDetail: "Automation Mode needs no authentication", problems: problems)
    }

    private func checkWifi() -> DoctorCheck {
        let wifiStatus = WifiStatus.readFromCoreWLAN()
        let problems = gathering {
            let wifiPort = try DoctorProbe.readHardwarePorts().first { $0.name == Self.wifiPortName }
            let currentAddress = try wifiPort.flatMap {
                DoctorProbe.parseEtherAddress(try DoctorProbe.readText("/sbin/ifconfig", [$0.device]))
            }
            return DoctorEvaluation.evaluateWifi(
                status: wifiStatus, hardwareAddress: wifiPort?.hardwareAddress,
                currentAddress: currentAddress)
        }
        return DoctorCheck(name: "wifi", passDetail: DoctorEvaluation.wifiPassDetail(wifiStatus), problems: problems)
    }

    private func checkXcode() -> DoctorCheck {
        let problems = gathering {
            let selectedPath = try DoctorProbe.readText("/usr/bin/xcode-select", ["-p"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let license = try DoctorProbe.run("/usr/bin/xcodebuild", ["-license", "check"])
            return DoctorEvaluation.evaluateXcode(selectedPath: selectedPath, licenseCheckExitStatus: license.exitStatus)
        }
        return DoctorCheck(name: "xcode", passDetail: "Xcode is selected and its license is accepted", problems: problems)
    }

    private func checkIOSRuntime() -> DoctorCheck {
        let majorVersions = DoctorProbe.listSimulatorRuntimeBundleNames().compactMap(DoctorProbe.parseIOSRuntimeMajorVersion)
        let problems = DoctorEvaluation.evaluateIOSRuntimes(majorVersions: majorVersions)
        return DoctorCheck(name: "ios-runtime", passDetail: "iOS \(majorVersions.max() ?? 0) runtime is installed", problems: problems)
    }

    private func checkSimulators() -> DoctorCheck {
        let deviceSet = homeDirectory.appending(path: "Library/Developer/CoreSimulator/Devices")
        let resolvedDeviceSet = DoctorProbe.resolveSymlinks(deviceSet.path)
        let problems = gathering {
            DoctorEvaluation.evaluateSimulators(
                resolvedDeviceSet: resolvedDeviceSet,
                isDeviceSetSymlink: (try? FileManager.default.destinationOfSymbolicLink(atPath: deviceSet.path)) != nil,
                deviceNames: try DoctorProbe.readDeviceNames(inDeviceSet: URL(filePath: resolvedDeviceSet, directoryHint: .isDirectory)),
                goldenNames: SimulatorPoolConfiguration.production.goldens.map(\.deviceName))
        }
        return DoctorCheck(name: "simulators", passDetail: "The device set is on \(Self.buildVolumePath) and has both golden devices", problems: problems)
    }

    private func checkInstalledTools() -> DoctorCheck {
        let tools = ["mac-run", "mac-node-dispatch", "macui"].map { "\(Self.installedBinPath)/\($0)" }
        let resolvedTools = tools.map { (linkPath: $0, resolvedPath: DoctorProbe.resolveSymlinks($0)) }
        let ownedPaths = resolvedTools.map(\.resolvedPath)
            + [Self.installedRrsyncPath, Self.installedAXePath]
        let ownership = ownedPaths.map { (path: $0, facts: DoctorProbe.readFileFacts(at: $0)) }
        // The ownership check reports each missing path once; the checks below skip those paths.
        let missingPaths = Set(ownership.filter { $0.facts == nil }.map(\.path))
        var problems = DoctorEvaluation.evaluateRootOwnership(ownership)
        problems += DoctorEvaluation.evaluateInstalledLinks(
            resolvedTools.filter { !missingPaths.contains($0.resolvedPath) }, libexecPath: Self.installedLibexecPath)
        if !missingPaths.contains(Self.installedAXePath) {
            problems += gathering {
                let axe = try DoctorProbe.readText("\(Self.installedAXePath)/axe", ["--version"])
                return DoctorEvaluation.evaluateAXeVersion(axe)
            }
        }
        if !missingPaths.contains(Self.installedRrsyncPath) {
            problems += gathering {
                let rrsync = try DoctorProbe.readTextFile(at: URL(filePath: Self.installedRrsyncPath))
                return DoctorEvaluation.evaluateRrsync(source: rrsync)
            }
        }
        return DoctorCheck(name: "installed-tools", passDetail: "The tools are installed under \(Self.installedLibexecPath), root-owned, with AXe \(AXePin.version)", problems: problems)
    }

    private func checkXCTestDriver() -> DoctorCheck {
        let paths = [
            Self.installedXCTestDriverPath,
            "\(Self.installedXCTestDriverPath)/MacNodeXCDriver.xctestrun",
            "\(Self.installedXCTestDriverPath)/Release/MacNodeXCDriverUITests-Runner.app",
        ]
        let ownership = paths.map { (path: $0, facts: DoctorProbe.readFileFacts(at: $0)) }
        return DoctorCheck(
            name: "xcdriver",
            passDetail: "The XCTest driver files are present under \(Self.installedXCTestDriverPath) and root-owned",
            problems: DoctorEvaluation.evaluateRootOwnership(ownership, fix: DoctorEvaluation.xcdriverInstallFix))
    }

    private func checkMacUIPermissions() -> DoctorCheck {
        let macuiPath = Result { try DoctorProbe.readMacUIPath() }
        let tccEntries = Result { try DoctorProbe.readTCCEntries(of: try macuiPath.get()) }
        var problems = gathering {
            let macui = try macuiPath.get()
            return DoctorEvaluation.evaluateMacUIPermissions(
                try DoctorProbe.readMacUIPermissions(of: macui, prompting: isInteractive),
                macui: macui, tccEntries: (try? tccEntries.get()) ?? [])
        }
        var signatureDescription = ""
        problems += gathering {
            let signature = try DoctorProbe.readMacUISignature(of: try macuiPath.get())
            signatureDescription = DoctorEvaluation.describeMacUISignature(signature)
            return DoctorEvaluation.evaluateMacUISignature(signature)
        }
        problems += gathering {
            DoctorEvaluation.evaluateFileAccessRequests(try tccEntries.get())
        }
        var reminderDescription = ""
        problems += gathering {
            let approval = try DoctorProbe.readScreenCaptureApproval(of: try macuiPath.get(), homeDirectory: homeDirectory)
            reminderDescription = DoctorEvaluation.describeNextScreenCaptureReminder(approval)
            return DoctorEvaluation.evaluateScreenCaptureApproval(approval, now: Date())
        }
        return DoctorCheck(
            name: "macui-permissions",
            passDetail: "macui has Accessibility and Screen Recording, is its own responsible process, is \(signatureDescription) and has not asked for file access\(reminderDescription)",
            problems: problems)
    }

    private func checkXcodeDiskAccess() -> DoctorCheck {
        let problems = gathering {
            let selectedPath = try? DoctorProbe.readText("/usr/bin/xcode-select", ["-p"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let clients = [DoctorProbe.xcodeBundleID] + (selectedPath.flatMap(DoctorEvaluation.xcodeAppPath(inSelectedPath:)).map { [$0] } ?? [])
            return DoctorEvaluation.evaluateXcodeDiskAccess(try DoctorProbe.readTCCEntries(ofAnyOf: clients))
        }
        return DoctorCheck(name: "xcode-disk-access", passDetail: "Xcode has Full Disk Access", problems: problems)
    }

    private func checkAuthorizedKey() -> DoctorCheck {
        let name = "authorized-key"
        let finder = SSHDKeysFileFinder(userName: NSUserName(), homeDirectory: homeDirectory.path, files: .production)
        let keysFile: String
        var ownershipProblems: [DoctorProblem] = []
        var isEditableByBuilder = true
        switch finder.find(configPath: sshdConfigPath) {
        case .undetermined(let reason):
            return DoctorCheck(name: name, passDetail: "", problems: DoctorEvaluation.evaluateUndeterminedKeysFile(reason: reason))
        case .homeFile(let path):
            keysFile = path
        case .outsideHomeFile(let path):
            keysFile = path
            ownershipProblems = DoctorEvaluation.evaluateRootOwnership(
                [(path: path, facts: DoctorProbe.readFileFacts(at: path))],
                fix: "Make \(path) root-owned and not writable by group or others (see Security notes in the README).")
            isEditableByBuilder = !ownershipProblems.isEmpty
        }
        let keyProblems = gathering {
            let keys = try DoctorProbe.readTextFile(at: URL(filePath: keysFile))
            return DoctorEvaluation.evaluateAuthorizedKeys(lines: keys.components(separatedBy: "\n"), isEditableByBuilder: isEditableByBuilder)
        }
        return DoctorCheck(
            name: name, passDetail: DoctorEvaluation.describeForcedKey(in: keysFile, isEditableByBuilder: isEditableByBuilder),
            problems: ownershipProblems + keyProblems)
    }

    private func checkSSDTemperature() -> DoctorCheck {
        let name = "ssd-temperature"
        guard FileManager.default.isExecutableFile(atPath: Self.smartctlPath) else {
            return .skipped(name: name, detail: "smartctl is not installed (Homebrew smartmontools)")
        }
        let problems = gathering {
            let mount = try DoctorProbe.readMount(of: Self.buildVolumePath)
            guard let disk = DoctorProbe.wholeDiskDevice(ofMountDevice: mount.device) else {
                throw DoctorProbeError("\(mount.device) is not a disk device")
            }
            let smartctl = try DoctorProbe.run(Self.smartctlPath, ["-A", disk])
            let output = String(decoding: smartctl.standardOutput, as: UTF8.self)
            return DoctorEvaluation.evaluateSSDTemperature(
                celsius: DoctorProbe.parseSmartctlTemperatureCelsius(output),
                smartctlExitStatus: smartctl.exitStatus, disk: disk,
                smartctlMessage: DoctorProbe.firstLine(of: smartctl.standardError))
        }
        return DoctorCheck(name: name, passDetail: "The SSD is below \(DoctorEvaluation.ssdWarningCelsius) C", problems: problems)
    }

    private func checkMemoryPressure() -> DoctorCheck {
        let pressure = MemoryPressure.readFromKernel()
        return DoctorCheck(
            name: "memory-pressure", passDetail: "Memory pressure is normal",
            problems: DoctorEvaluation.evaluateMemoryPressure(pressure))
    }

    private func checkFreeDisk() -> DoctorCheck {
        let problems = gathering {
            DoctorEvaluation.evaluateFreeDisk(freeBytes: try GarbageCollector.readFreeDiskBytes(of: paths.root))
        }
        return DoctorCheck(name: "free-disk", passDetail: "At least 150 GB are free", problems: problems)
    }

    private func checkInternalDisk() -> DoctorCheck {
        var passDetail = ""
        let problems = gathering {
            let freeBytes = try InternalDisk.readFreeBytes(stageRoot: paths.stageRoot, homeDirectory: homeDirectory)
            let stageBytes = try InternalDisk.readStageBytes(paths: paths)
            passDetail =
                "\(TestStagePlanner.describe(bytes: freeBytes)) free on the internal disk; "
                + "test stages use \(TestStagePlanner.describe(bytes: stageBytes))"
            return DoctorEvaluation.evaluateInternalDisk(freeBytes: freeBytes, stageBytes: stageBytes)
        }
        return DoctorCheck(name: "internal-disk", passDetail: passDetail, problems: problems)
    }

    private func checkDesktop() -> DoctorCheck {
        let desktop = DesktopPreparation.live
        let problems = DoctorEvaluation.evaluateDesktop(apps: desktop.readApps(), systemDialogs: desktop.readSystemDialogs())
        return DoctorCheck(
            name: "desktop", passDetail: "No app besides Finder is visible and no system dialog is on screen", problems: problems)
    }

    private func checkLastCleanup() -> DoctorCheck {
        let gcLog = paths.gcLogFile
        let problems = gathering {
            guard FileManager.default.fileExists(atPath: gcLog.path) else {
                return DoctorEvaluation.evaluateLastCleanup(lastNightlyRun: nil, now: Date())
            }
            let lastRun = DoctorProbe.parseLastNightlyCleanup(gcLog: try DoctorProbe.readTextFile(at: gcLog))
            return DoctorEvaluation.evaluateLastCleanup(lastNightlyRun: lastRun, now: Date())
        }
        return DoctorCheck(name: "last-cleanup", passDetail: "The nightly cleanup ran in the last 26 hours", problems: problems)
    }

    private func checkDrain() -> DoctorCheck {
        let isDraining = FileManager.default.fileExists(atPath: paths.drainFile.path)
        return DoctorCheck(
            name: "drain", passDetail: "The Mac is not draining",
            problems: DoctorEvaluation.evaluateDrain(isDraining: isDraining))
    }
}

/// Judges facts the probes read. No I/O.
enum DoctorEvaluation {
    static let expectedMacIP = "192.168.1.210"
    static let unraidHostIP = "192.168.1.172"
    static let expectedDisplayResolution = "1920 x 1080"
    static let minimumIOSMajorVersion = 26
    static let weakWifiRSSIDbm = -65
    static let ssdWarningCelsius = 70
    static let nightlyCleanupMaximumAge: TimeInterval = 26 * 3600
    static let macuiOptionalNote =
        "these grants are needed only for sessions started with driver macui, and the default XCTest driver needs none"
    static let authorizedKeysEditableNote = "Warning: builder can edit this file, so builder can remove the forced command."

    private static let forcedCommandOption = "command=\"/usr/local/bin/mac-node-dispatch\""
    private static let rrsyncLine = "RSYNC = '/opt/homebrew/bin/rsync'"
    private static let installFix = "Run 'sudo install/mac.sh' from the admin clone."
    static let xcdriverInstallFix = "Run 'make dist' and then 'sudo install/mac.sh' from the admin clone."
    private static let modeWritableByGroupOrOthers = 0o022

    static func evaluateMacIP(addresses: [(interface: String, address: String?)]) -> [DoctorProblem] {
        guard !addresses.contains(where: { $0.address == expectedMacIP }) else { return [] }
        let found = addresses.map { "\($0.interface): \($0.address ?? "no address")" }.joined(separator: ", ")
        return [
            .fail(
                "no interface has \(expectedMacIP) (\(found))",
                fix: "Set Static DHCP leases for .210 (Mac) and .172 (Unraid host) in the Fios router.")
        ]
    }

    static func evaluateBuildVolume(mount: MountFacts, probeFailure: String?, spotlight: SpotlightIndexing?) -> [DoctorProblem] {
        var problems: [DoctorProblem] = []
        if mount.mountPoint != Doctor.buildVolumePath {
            problems.append(.fail("\(Doctor.buildVolumePath) is not a mount point (it is on \(mount.mountPoint))", fix: "Mount the SSD."))
        }
        if let probeFailure {
            problems.append(
                .fail(
                    probeFailure,
                    fix: "In System Settings > General > Sharing > Remote Login enable \"Allow full disk access for remote users\"."))
        }
        if mount.isOwnershipIgnored {
            problems.append(.fail("ownership is disabled on \(Doctor.buildVolumePath)", fix: "Run 'sudo diskutil enableOwnership \(Doctor.buildVolumePath)'."))
        }
        switch spotlight {
        case .disabled: break
        case .enabled:
            problems.append(.fail("Spotlight indexes \(Doctor.buildVolumePath)", fix: "Run 'sudo mdutil -i off \(Doctor.buildVolumePath)'."))
        case nil:
            problems.append(.warn("mdutil -s printed neither 'Indexing disabled' nor 'Indexing enabled'", fix: "Run 'sudo mdutil -i off \(Doctor.buildVolumePath)'."))
        }
        return problems
    }

    static func evaluateOwnedFolders(_ entries: [(path: String, facts: FileFacts?)], currentUserID: UInt32) -> [DoctorProblem] {
        let fix = installFix
        return entries.compactMap { entry in
            guard let facts = entry.facts else { return .fail("\(entry.path) does not exist", fix: fix) }
            return facts.ownerID == currentUserID ? nil : .fail("\(entry.path) is owned by uid \(facts.ownerID), not uid \(currentUserID)", fix: fix)
        }
    }

    static func evaluateConsoleOwner(_ ownerName: String, expected: String) -> [DoctorProblem] {
        guard ownerName != expected else { return [] }
        return [
            .fail(
                "/dev/console is owned by \(ownerName), not \(expected)",
                fix: "Log the \(ownerName) account out and enable automatic login for \(expected).")
        ]
    }

    static func evaluateScreenAwake(consoleSession: ConsoleSession?, powerSettings: [String: Int]) -> [DoctorProblem] {
        var problems: [DoctorProblem] = []
        let unlockFix = "Unlock over Screen Sharing and turn off the lock screen."
        if let consoleSession {
            if consoleSession.isScreenLocked {
                problems.append(.fail("the screen of \(consoleSession.userName) is locked", fix: unlockFix))
            }
        } else {
            problems.append(.fail("no user is logged in on the console", fix: unlockFix))
        }
        for setting in ["displaysleep", "sleep"] {
            guard let minutes = powerSettings[setting] else {
                problems.append(.warn("pmset -g does not show \(setting)", fix: "Run 'sudo pmset -a displaysleep 0 sleep 0'."))
                continue
            }
            if minutes != 0 {
                problems.append(.fail("\(setting) is \(minutes) minutes, not 0", fix: "Run 'sudo pmset -a displaysleep 0 sleep 0'."))
            }
        }
        return problems
    }

    static func evaluateDisplays(resolutions: [String]) -> [DoctorProblem] {
        let fix = "Fit the HDMI dummy plug and set 1920×1080."
        guard !resolutions.isEmpty else {
            return [.warn("this session sees no display", fix: fix)]
        }
        guard resolutions.contains(where: { $0.contains(expectedDisplayResolution) }) else {
            return [.fail("no display is at \(expectedDisplayResolution) (\(resolutions.joined(separator: ", ")))", fix: fix)]
        }
        return []
    }

    static func evaluateAutomationMode(_ mode: AutomationMode?) -> [DoctorProblem] {
        let fix = "Run 'sudo automationmodetool enable-automationmode-without-authentication'."
        switch mode {
        case .withoutAuthentication: return []
        case .requiresAuthentication: return [.fail("Automation Mode requires authentication", fix: fix)]
        case nil: return [.warn("automationmodetool printed an unknown status", fix: fix)]
        }
    }

    static func wifiPassDetail(_ status: WifiStatus?) -> String {
        guard let status else { return "Wi-Fi is not associated" }
        return "RSSI \(status.rssiDbm) dBm, transmit rate \(Int(status.transmitRateMbps)) Mbps, Private Wi-Fi Address off"
    }

    /// What `ifconfig` prints instead of the real address when macOS withholds it from the calling process,
    /// as seen when mac-run runs it over SSH while the same command in the login shell shows the real one.
    static let redactedWifiAddress = "02:00:00:00:00:00"

    static func evaluateWifi(status: WifiStatus?, hardwareAddress: String?, currentAddress: String?) -> [DoctorProblem] {
        var problems: [DoctorProblem] = []
        if let status {
            if status.rssiDbm < weakWifiRSSIDbm {
                problems.append(
                    .warn(
                        "RSSI is \(status.rssiDbm) dBm (worse than \(weakWifiRSSIDbm)), transmit rate \(Int(status.transmitRateMbps)) Mbps",
                        fix: "Move the Mac or the access point."))
            }
        } else {
            problems.append(.warn("Wi-Fi is not associated, so RSSI and transmit rate are unknown", fix: ""))
        }
        let privateAddressFix = "Turn off Private Wi-Fi Address for the network."
        guard let hardwareAddress, let currentAddress else {
            problems.append(.warn("the Wi-Fi hardware address or the current address could not be read", fix: privateAddressFix))
            return problems
        }
        if currentAddress == redactedWifiAddress {
            problems.append(
                .warn(
                    "macOS hides the current Wi-Fi address from this process (\(redactedWifiAddress)); check Private Wi-Fi Address by hand",
                    fix: privateAddressFix))
            return problems
        }
        if hardwareAddress.lowercased() != currentAddress.lowercased() {
            problems.append(.fail("Private Wi-Fi Address is on (current \(currentAddress), hardware \(hardwareAddress))", fix: privateAddressFix))
        }
        return problems
    }

    static func evaluateXcode(selectedPath: String, licenseCheckExitStatus: Int32) -> [DoctorProblem] {
        var problems: [DoctorProblem] = []
        let isInsideXcodeApp = selectedPath.split(separator: "/").contains { $0.hasPrefix("Xcode") && $0.hasSuffix(".app") }
        if !isInsideXcodeApp {
            problems.append(.fail("xcode-select points to \(selectedPath), not an Xcode app", fix: "Run 'sudo xcode-select -s /Applications/Xcode.app'."))
        }
        if licenseCheckExitStatus != 0 {
            problems.append(.fail("xcodebuild -license check exited \(licenseCheckExitStatus)", fix: "Run 'sudo xcodebuild -license accept'."))
        }
        return problems
    }

    static func evaluateIOSRuntimes(majorVersions: [Int]) -> [DoctorProblem] {
        guard let newest = majorVersions.max() else {
            return [.fail("no iOS simulator runtime is installed", fix: "Run 'xcodebuild -downloadPlatform iOS'.")]
        }
        guard newest >= minimumIOSMajorVersion else {
            return [.fail("the newest iOS runtime is \(newest), need \(minimumIOSMajorVersion) or newer", fix: "Run 'xcodebuild -downloadPlatform iOS'.")]
        }
        return []
    }

    static func evaluateSimulators(resolvedDeviceSet: String, isDeviceSetSymlink: Bool, deviceNames: [String], goldenNames: [String]) -> [DoctorProblem] {
        let fix = "Move the device set as docs/mac-run.md \"Where devices live\" says, then run 'mac-run sims-setup' as builder."
        var problems: [DoctorProblem] = []
        if !isDeviceSetSymlink || resolvedDeviceSet != Doctor.simulatorDevicesPath {
            problems.append(.fail("the device set resolves to \(resolvedDeviceSet), not a symlink to \(Doctor.simulatorDevicesPath)", fix: fix))
        }
        let missingGoldens = goldenNames.filter { !deviceNames.contains($0) }
        if !missingGoldens.isEmpty {
            problems.append(.fail("missing golden devices: \(missingGoldens.joined(separator: ", "))", fix: fix))
        }
        return problems
    }

    static func evaluateInstalledLinks(
        _ tools: [(linkPath: String, resolvedPath: String)], libexecPath: String
    ) -> [DoctorProblem] {
        tools.compactMap { tool in
            tool.resolvedPath.hasPrefix(libexecPath + "/")
                ? nil : .fail("\(tool.linkPath) resolves to \(tool.resolvedPath), not into \(libexecPath)", fix: installFix)
        }
    }

    static func evaluateRootOwnership(_ entries: [(path: String, facts: FileFacts?)], fix: String = installFix) -> [DoctorProblem] {
        entries.compactMap { entry in
            guard let facts = entry.facts else { return .fail("\(entry.path) is missing", fix: fix) }
            if facts.ownerID != 0 { return .fail("\(entry.path) is owned by uid \(facts.ownerID), not root", fix: fix) }
            if facts.permissions & modeWritableByGroupOrOthers != 0 {
                return .fail("\(entry.path) is writable by group or others (mode \(String(facts.permissions, radix: 8)))", fix: fix)
            }
            return nil
        }
    }

    static func evaluateAXeVersion(_ versionOutput: String) -> [DoctorProblem] {
        versionOutput.contains(AXePin.version)
            ? [] : [.fail("axe --version does not name the pinned \(AXePin.version)", fix: installFix)]
    }

    static func evaluateRrsync(source: String) -> [DoctorProblem] {
        source.components(separatedBy: "\n").contains(rrsyncLine)
            ? [] : [.fail("the installed rrsync lacks the line \(rrsyncLine)", fix: installFix)]
    }

    /// A grant that is missing is a stale entry when `tccEntries` has an allowed row for this `macui` path: System
    /// Settings lists it, but it was made for an earlier build, so macOS does not apply it.
    static func evaluateMacUIPermissions(_ permissions: MacUIPermissions, macui: String, tccEntries: [TCCEntry]) -> [DoctorProblem] {
        let fix = MacUIGrants.ownerStep(macui: macui)
        let services = [
            (name: "Accessibility", service: DoctorProbe.accessibilityService),
            (name: "Screen Recording", service: DoctorProbe.screenCaptureService),
        ]
        let missingGrants = services.filter { permissions.missingGrantNames.contains($0.name) }
        var problems: [DoctorProblem] = missingGrants.map { grant in
            let isListedInSettings = tccEntries.contains { $0.service == grant.service && $0.authValue == DoctorProbe.allowedAuthValue }
            return .warn(
                isListedInSettings
                    ? "System Settings lists macui for \(grant.name), but the entry belongs to an earlier build: remove it, then add \(macui) again."
                    : "macui has no \(grant.name) permission",
                fix: fix)
        }
        if permissions.responsibility != "disclaimed" {
            problems.append(.warn("macui responsibility is \(permissions.responsibility), not disclaimed, so grants may not apply", fix: fix))
        }
        guard let first = problems.first else { return [] }
        let firstWithNote = DoctorProblem(status: first.status, detail: "\(first.detail); \(macuiOptionalNote)", fix: first.fix)
        return [firstWithNote] + problems.dropFirst()
    }

    static func describeMacUISignature(_ signature: MacUISignature) -> String {
        switch signature {
        case .adHoc: "signed ad hoc"
        case .identity(let authority, let teamIdentifier):
            "signed by \(authority)" + (teamIdentifier.map { ", team \($0)" } ?? "")
        }
    }

    static func evaluateMacUISignature(_ signature: MacUISignature) -> [DoctorProblem] {
        guard case .adHoc = signature else { return [] }
        return [
            .warn(
                "macui is signed ad hoc, so macOS ties its grants to this exact build",
                fix: "Approve macui again after every install, or install a macui signed with a Developer ID (make dist SIGN_IDENTITY=\"...\", see the README) to approve it once.")
        ]
    }

    /// The `.app` folder inside the path `xcode-select -p` prints; nil for the Command Line Tools.
    static func xcodeAppPath(inSelectedPath selectedPath: String) -> String? {
        let components = selectedPath.components(separatedBy: "/")
        guard let appIndex = components.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return components[...appIndex].joined(separator: "/")
    }

    /// `xctest` runs for package and unit tests and macOS charges its access to `/Volumes/Build` to Xcode. A missing row
    /// is only a warning: the per-user Removable Volumes grant is in builder's own TCC database, which is not readable here.
    static func evaluateXcodeDiskAccess(_ xcodeEntries: [TCCEntry]) -> [DoctorProblem] {
        let isAllowed = xcodeEntries.contains { $0.service == DoctorProbe.allFilesService && $0.authValue == DoctorProbe.allowedAuthValue }
        guard !isAllowed else { return [] }
        return [
            .warn(
                "the system TCC database has no Full Disk Access row for Xcode; macOS package and unit tests may stop at a removable-volume prompt on \(Doctor.buildVolumePath)",
                fix: "System Settings › Privacy & Security › Full Disk Access: add /Applications/Xcode.app and switch it on; without it macOS package and unit tests can stop at a removable-volume prompt")
        ]
    }

    static func evaluateFileAccessRequests(_ entries: [TCCEntry]) -> [DoctorProblem] {
        entries.filter { DoctorProbe.fileAccessServices.contains($0.service) }.map { entry in
            .warn(
                "macui asked for file access (\(entry.service), \(entry.lastModified)): something handed it a path on \(Doctor.buildVolumePath). mac-node keeps macui's files on the internal disk; if a dialog for macui is on screen, either answer is fine.",
                fix: "")
        }
    }

    /// macOS asks once per executable path to let `macui` capture without the system picker, and again after the
    /// privacy hint date. The alert can only be answered at the Mac, and it swallows clicks meanwhile.
    static func evaluateScreenCaptureApproval(_ approval: ScreenCaptureApproval?, now: Date) -> [DoctorProblem] {
        guard let approval else {
            return [.warn("macOS will ask once to let macui capture the screen without the picker; at its first capture someone at the Mac must answer Allow", fix: "")]
        }
        guard let hintDate = approval.privacyHintDate, hintDate < now else { return [] }
        return [.warn("macOS will show macui's screen-capture alert again at its next capture; answer Allow at the Mac", fix: "")]
    }

    static func describeNextScreenCaptureReminder(_ approval: ScreenCaptureApproval?) -> String {
        guard let hintDate = approval?.privacyHintDate else { return "" }
        return "; next screen-capture reminder \(hintDate.formatted(.iso8601.year().month().day()))"
    }

    static func evaluateUndeterminedKeysFile(reason: String) -> [DoctorProblem] {
        [
            .warn(
                "cannot tell which file sshd reads for builder's keys: \(reason)",
                fix: "Check AuthorizedKeysFile and the Match blocks for builder in /etc/ssh/sshd_config and /etc/ssh/sshd_config.d; then run 'sudo install/mac.sh authorize-key'.")
        ]
    }

    static func describeForcedKey(in keysFile: String, isEditableByBuilder: Bool) -> String {
        let note = isEditableByBuilder ? authorizedKeysEditableNote : "Only root can edit \(keysFile)."
        return "The key from \(unraidHostIP) is forced to mac-node-dispatch in \(keysFile), which sshd reads for builder. \(note)"
    }

    /// Never puts key material into a detail: only the options before the key type. The note that builder can edit the
    /// file is added to a problem only while builder can.
    static func evaluateAuthorizedKeys(lines: [String], isEditableByBuilder: Bool) -> [DoctorProblem] {
        let fix = "Run 'sudo install/mac.sh authorize-key'."
        let editableNote = isEditableByBuilder ? [DoctorProblem.warn(authorizedKeysEditableNote, fix: "")] : []
        guard let line = lines.first(where: { $0.contains("from=\"\(unraidHostIP)\"") }) else {
            return [.fail("no authorized key is restricted to from=\"\(unraidHostIP)\"", fix: fix)] + editableNote
        }
        let options = DoctorProbe.authorizedKeyOptions(of: line)
        var problems: [DoctorProblem] = []
        if !line.hasPrefix(forcedCommandOption) {
            problems.append(.fail("the key from \(unraidHostIP) does not start with \(forcedCommandOption) (options: \(options))", fix: fix))
        }
        if !options.split(separator: ",").contains("restrict") {
            problems.append(.fail("the key from \(unraidHostIP) lacks the restrict option (options: \(options))", fix: fix))
        }
        return problems.isEmpty ? [] : problems + editableNote
    }

    static func evaluateSSDTemperature(celsius: Int?, smartctlExitStatus: Int32, disk: String, smartctlMessage: String) -> [DoctorProblem] {
        let fix = "Improve airflow around the enclosure."
        guard let celsius else {
            return [.warn("smartctl -A \(disk) exited \(smartctlExitStatus) and showed no temperature (\(smartctlMessage)); it may need -d flags", fix: "")]
        }
        guard celsius >= ssdWarningCelsius else { return [] }
        return [.warn("the SSD is at \(celsius) C (warning from \(ssdWarningCelsius) C)", fix: fix)]
    }

    static func evaluateMemoryPressure(_ pressure: MemoryPressure?) -> [DoctorProblem] {
        switch pressure {
        case .normal: return []
        case .some(let level):
            return [.warn("memory pressure is \(level.rawValue)", fix: "Drop to one simulator slot.")]
        case nil: return [.warn("the kernel memory pressure level could not be read", fix: "")]
        }
    }

    static func evaluateFreeDisk(freeBytes: Int) -> [DoctorProblem] {
        let minimumFreeBytes = GarbageCollectionPolicy.minimumFreeBytes
        guard freeBytes < minimumFreeBytes else { return [] }
        return [.warn("\(freeBytes / 1_000_000_000) GB free, below \(minimumFreeBytes / 1_000_000_000) GB", fix: "Run 'mac-test gc'.")]
    }

    static func evaluateInternalDisk(freeBytes: Int, stageBytes: Int) -> [DoctorProblem] {
        let minimumFreeBytes = TestStagePlanner.minimumFreeBytesAfterStaging
        guard freeBytes < minimumFreeBytes else { return [] }
        let free = TestStagePlanner.describe(bytes: freeBytes)
        let minimum = TestStagePlanner.describe(bytes: minimumFreeBytes)
        let stages = TestStagePlanner.describe(bytes: stageBytes)
        return [
            .warn(
                "\(free) free on the internal disk, below \(minimum); test stages use \(stages)",
                fix: "Free space on the Mac's internal disk (caches, old downloads, Xcode archives), or run 'mac-test gc' to delete old test stages.")
        ]
    }

    static func evaluateDesktop(apps: [DesktopApp], systemDialogs: [SystemDialog]) -> [DoctorProblem] {
        var problems: [DoctorProblem] = []
        let visibleApps = DesktopPreparation.chooseAppsToHide(from: apps, keeping: DesktopPreparation.finderBundleID)
        if !visibleApps.isEmpty {
            let verb = visibleApps.count == 1 ? "is" : "are"
            problems.append(
                .warn(
                    "\(visibleApps.map(\.name).joined(separator: ", ")) \(verb) visible on builder's desktop; "
                        + "macOS UI test runs and sessions hide them",
                    fix: "Nothing is needed; to see a clean desktop now, hide them over Screen Sharing."))
        }
        if !systemDialogs.isEmpty {
            problems.append(
                .warn(
                    systemDialogs.map(DesktopPreparation.describeUnanswerableDialog).joined(separator: "; "),
                    fix: "Answer or close the dialog over Screen Sharing; mac-node never clicks it."))
        }
        return problems
    }

    static func evaluateLastCleanup(lastNightlyRun: Date?, now: Date) -> [DoctorProblem] {
        let fix = "Check the VM's mac-node timers with systemctl list-timers 'mac-node-*'."
        guard let lastNightlyRun else {
            return [.warn("gc.log has no finished nightly cleanup (schedule=nightly dry_run=false)", fix: fix)]
        }
        let hoursAgo = Int(now.timeIntervalSince(lastNightlyRun) / 3600)
        guard now.timeIntervalSince(lastNightlyRun) <= nightlyCleanupMaximumAge else {
            return [.warn("the last nightly cleanup was \(hoursAgo) hours ago", fix: fix)]
        }
        return []
    }

    static func evaluateMacOSProofs(
        current: String, lastPassed: String?, menuProof: ProofRecords.MenuProof?
    ) -> [DoctorProblem] {
        let changed = lastPassed.flatMap { $0 == current ? nil : $0 }
        // A failed check is stored for this harness and macOS build, so no later start of them runs it again.
        if case .failed(let problem) = menuProof {
            let since = changed.map { "; the checks last passed on \($0)" } ?? ""
            return [
                .warn(
                    "menus in hidden copies are drawn stand-ins on macOS \(current): \(problem)\(since)",
                    fix: "See \(ProofRecords.partsDocument)."),
            ]
        }
        return changed.map {
            [
                .warn(
                    "macOS is \(current), and the checks of hidden copies last passed on \($0)",
                    fix: "Start a live session, which runs them again."),
            ]
        } ?? []
    }

    static func evaluateDrain(isDraining: Bool) -> [DoctorProblem] {
        isDraining ? [.warn("the Mac is draining: new jobs and sessions are refused", fix: "Run 'mac-test drain --resume'.")] : []
    }
}
