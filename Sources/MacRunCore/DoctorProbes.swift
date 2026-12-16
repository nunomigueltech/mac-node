import Foundation

struct DoctorProbeError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

struct MountFacts: Equatable {
    let mountPoint: String
    let device: String
    let isOwnershipIgnored: Bool

    init(mountPoint: String, device: String, flags: UInt32) {
        self.mountPoint = mountPoint
        self.device = device
        self.isOwnershipIgnored = flags & UInt32(MNT_IGNORE_OWNERSHIP) != 0
    }
}

enum SpotlightIndexing: Equatable {
    case enabled
    case disabled
}

struct ConsoleSession: Equatable {
    let userName: String
    let isScreenLocked: Bool
}

enum AutomationMode: Equatable {
    case withoutAuthentication
    case requiresAuthentication
}

struct HardwarePort: Equatable {
    let name: String
    let device: String
    let hardwareAddress: String
}

struct FileFacts: Equatable {
    let path: String
    let ownerID: UInt32
    let permissions: Int
}

struct MacUIPermissions: Decodable, Equatable {
    let accessibility: Bool
    let screenRecording: Bool
    let responsibility: String

    /// Names of the grants that are missing, in the order the owner is told about them.
    var missingGrantNames: [String] {
        [accessibility ? nil : "Accessibility", screenRecording ? nil : "Screen Recording"].compactMap { $0 }
    }
}

/// How the installed `macui` is signed. Ad-hoc signatures change with every build, so macOS drops the
/// privacy grants of an ad-hoc `macui` whenever it is reinstalled.
enum MacUISignature: Equatable {
    case adHoc
    case identity(authority: String, teamIdentifier: String?)
}

/// A row of the TCC database that names `macui`: a request for file access, or the Accessibility or Screen
/// Recording entry that System Settings lists. `authValue` 2 is "allowed".
struct TCCEntry: Equatable {
    let service: String
    let authValue: Int
    let lastModified: String
}

/// What replayd recorded about one executable's screen capture without the system picker. macOS shows its
/// alert again once `privacyHintDate` has passed; it is nil when the entry has no such date.
struct ScreenCaptureApproval: Equatable {
    let privacyHintDate: Date?
}

/// Everything that reads the system: subprocesses, files and `statfs`, and the pure parsers of their output.
enum DoctorProbe {
    static let toolTimeoutSeconds: TimeInterval = 20

    // MARK: Subprocesses and files

    static func run(_ executablePath: String, _ arguments: [String]) throws -> ProcessOutput {
        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            throw DoctorProbeError("\(executablePath) is not installed or not executable")
        }
        do {
            return try ProcessRunner.run(executablePath, arguments, timeoutSeconds: toolTimeoutSeconds)
        } catch {
            throw DoctorProbeError("\(executablePath) could not be run: \(error.localizedDescription)")
        }
    }

    /// Standard output of a command that must exit 0.
    static func readText(_ executablePath: String, _ arguments: [String]) throws -> String {
        let output = try run(executablePath, arguments)
        guard output.exitStatus == 0 else {
            throw DoctorProbeError(
                "\(executablePath) exited \(output.exitStatus): \(firstLine(of: output.standardError))")
        }
        return String(decoding: output.standardOutput, as: UTF8.self)
    }

    static func readIPv4Address(of interface: String) throws -> String? {
        // ipconfig exits 1 and prints nothing when the interface has no address.
        parseIPv4Address(String(decoding: try run("/usr/sbin/ipconfig", ["getifaddr", interface]).standardOutput, as: UTF8.self))
    }

    static func readHardwarePorts() throws -> [HardwarePort] {
        parseHardwarePorts(try readText("/usr/sbin/networksetup", ["-listallhardwareports"]))
    }

    static func readMount(of path: String) throws -> MountFacts {
        var info = statfs()
        guard statfs(path, &info) == 0 else {
            throw DoctorProbeError("cannot statfs \(path): \(String(cString: strerror(errno)))")
        }
        let mountPoint = withUnsafeBytes(of: &info.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        let device = withUnsafeBytes(of: &info.f_mntfromname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        return MountFacts(
            mountPoint: mountPoint, device: device, flags: info.f_flags)
    }

    /// Creates and removes exactly `probeFile`.
    static func verifyCanCreateAndRemove(_ probeFile: URL) throws {
        guard FileManager.default.createFile(atPath: probeFile.path, contents: Data()) else {
            throw DoctorProbeError("cannot create \(probeFile.path)")
        }
        try FileManager.default.removeItem(at: probeFile)
    }

    /// `nil` when the path does not exist.
    static func readFileFacts(at path: String) -> FileFacts? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
            let ownerID = attributes[.ownerAccountID] as? NSNumber,
            let permissions = attributes[.posixPermissions] as? NSNumber
        else { return nil }
        return FileFacts(path: path, ownerID: ownerID.uint32Value, permissions: permissions.intValue)
    }

    static func resolveSymlinks(_ path: String) -> String {
        URL(filePath: path).resolvingSymlinksInPath().path
    }

    static func readTextFile(at url: URL) throws -> String {
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw DoctorProbeError("cannot read \(url.path): \(error.localizedDescription)")
        }
    }

    static func readConsoleOwnerName() throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: "/dev/console")
        guard let ownerName = attributes[.ownerAccountName] as? String else {
            throw DoctorProbeError("cannot read the owner of /dev/console")
        }
        return ownerName
    }

    static func readDeviceNames(inDeviceSet deviceSet: URL) throws -> [String] {
        let deviceDirectories: [URL]
        do {
            deviceDirectories = try FileManager.default.contentsOfDirectory(
                at: deviceSet, includingPropertiesForKeys: nil)
        } catch {
            throw DoctorProbeError("cannot list \(deviceSet.path): \(error.localizedDescription)")
        }
        return deviceDirectories.compactMap { deviceDirectory in
            guard let data = try? Data(contentsOf: deviceDirectory.appending(path: "device.plist")) else { return nil }
            return parseDeviceName(devicePlist: data)
        }
    }

    /// Bundle names such as `iOS 27.2.simruntime` found on disk, without asking CoreSimulator.
    static func listSimulatorRuntimeBundleNames() -> [String] {
        let runtimesSubpath = "Library/Developer/CoreSimulator/Profiles/Runtimes"
        let volumeParents = [
            "/Library/Developer/CoreSimulator/Volumes",
            "/private/var/run/com.apple.security.cryptexd/mnt",
        ]
        let mountedRuntimeDirectories = volumeParents.flatMap { parent in
            listDirectory(parent).map { "\(parent)/\($0)/\(runtimesSubpath)" }
        }
        let runtimeDirectories = ["/Library/Developer/CoreSimulator/Profiles/Runtimes"] + mountedRuntimeDirectories
        return runtimeDirectories.flatMap(listDirectory).filter { $0.hasSuffix(".simruntime") }
    }

    private static func listDirectory(_ path: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
    }

    /// The real path of the `macui` next to this executable: the path macOS keys its privacy grants by.
    static func readMacUIPath() throws -> String {
        resolveSymlinks(try ExecutableLocation.currentExecutableDirectory().appending(path: "macui").path)
    }

    /// `codesign -dvv` prints its description on standard error.
    static func readMacUISignature(of macui: String) throws -> MacUISignature {
        let output = try run("/usr/bin/codesign", ["-dvv", macui])
        guard output.exitStatus == 0 else {
            throw DoctorProbeError("codesign -dvv \(macui) exited \(output.exitStatus): \(firstLine(of: output.standardError))")
        }
        return try parseMacUISignature(String(decoding: output.standardError, as: UTF8.self))
    }

    /// The file-access, Accessibility and Screen Recording rows of the system TCC database that name `macui`.
    /// The query is fixed and the client is compared here, so no path ever becomes part of SQL.
    static func readTCCEntries(of macui: String) throws -> [TCCEntry] {
        try readTCCEntries(ofAnyOf: [macui])
    }

    /// The same rows for several client names, such as the bundle ID and the app path of one application.
    static func readTCCEntries(ofAnyOf clients: [String]) throws -> [TCCEntry] {
        let output = try readText("/usr/bin/sqlite3", ["-readonly", "-separator", "\t", tccDatabasePath, tccQuery])
        return parseTCCEntries(sqliteOutput: output, clients: clients)
    }

    static func readMacUIPermissions(of macui: String, prompting: Bool) throws -> MacUIPermissions {
        if prompting {
            _ = try run(macui, ["permissions", "--prompt"])
        }
        return try parseMacUIPermissions(try readText(macui, ["permissions"]))
    }

    static let tccDatabasePath = "/Library/Application Support/com.apple.TCC/TCC.db"

    /// Asking to read files on `/Volumes/Build` (a removable volume to macOS) or anywhere (all files) from a
    /// process that has not been granted that.
    static let fileAccessServices = [allFilesService, "kTCCServiceSystemPolicyRemovableVolumes"]

    /// The entries System Settings lists under Accessibility and Screen Recording.
    static let accessibilityService = "kTCCServiceAccessibility"
    static let screenCaptureService = "kTCCServiceScreenCapture"
    static let allowedAuthValue = 2
    static let allFilesService = "kTCCServiceSystemPolicyAllFiles"
    static let xcodeBundleID = "com.apple.dt.Xcode"

    private static var tccQuery: String {
        let services = (fileAccessServices + [accessibilityService, screenCaptureService]).map { "'\($0)'" }.joined(separator: ",")
        let lastModifiedAsText = "case typeof(last_modified) when 'integer' then datetime(last_modified,'unixepoch','localtime') else last_modified end"
        return "select service,client,auth_value,\(lastModifiedAsText) from access where service in (\(services))"
    }

    // MARK: Pure parsers

    static func firstLine(of data: Data) -> String {
        String(decoding: data, as: UTF8.self).split(separator: "\n").first.map(String.init) ?? "no message"
    }

    /// The address printed by `ipconfig getifaddr`, `nil` when the interface has none.
    static func parseIPv4Address(_ ipconfigOutput: String) -> String? {
        let address = ipconfigOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        return address.isEmpty ? nil : address
    }

    static func parseSpotlightIndexing(_ mdutilOutput: String) -> SpotlightIndexing? {
        if mdutilOutput.contains("Indexing disabled") { return .disabled }
        if mdutilOutput.contains("Indexing enabled") { return .enabled }
        return nil
    }

    /// Integer settings of `pmset -g`, for example `["sleep": 0, "displaysleep": 0]`.
    static func parsePmsetSettings(_ pmsetOutput: String) -> [String: Int] {
        var settings: [String: Int] = [:]
        for line in pmsetOutput.split(separator: "\n") {
            let words = line.split(separator: " ", omittingEmptySubsequences: true)
            if words.count >= 2, let value = Int(words[1]) {
                settings[String(words[0])] = value
            }
        }
        return settings
    }

    /// The session on the console in the plist of `ioreg -n Root -d1 -a`; `nil` when nobody is on the console.
    static func parseConsoleSession(ioregPlist: Data) throws -> ConsoleSession? {
        guard let root = try? PropertyListSerialization.propertyList(from: ioregPlist, format: nil) as? [String: Any]
        else { throw DoctorProbeError("ioreg did not print a property list") }
        let sessions = root["IOConsoleUsers"] as? [[String: Any]] ?? []
        guard let onConsole = sessions.first(where: { $0["kCGSSessionOnConsoleKey"] as? Bool == true }) else {
            return nil
        }
        return ConsoleSession(
            userName: onConsole["kCGSSessionUserNameKey"] as? String ?? "unknown",
            isScreenLocked: onConsole["CGSSessionScreenIsLocked"] as? Bool ?? false)
    }

    /// Resolution strings of every connected display in `system_profiler SPDisplaysDataType -json`.
    static func parseDisplayResolutions(systemProfilerJSON: Data) throws -> [String] {
        let resolutionKeys = ["_spdisplays_resolution", "_spdisplays_pixels", "spdisplays_pixelresolution"]
        guard let root = try? JSONSerialization.jsonObject(with: systemProfilerJSON) as? [String: Any],
            let adapters = root["SPDisplaysDataType"] as? [[String: Any]]
        else { throw DoctorProbeError("system_profiler printed unexpected JSON") }
        let displays = adapters.flatMap { $0["spdisplays_ndrvs"] as? [[String: Any]] ?? [] }
        return displays.map { display in
            resolutionKeys.compactMap { display[$0] as? String }.joined(separator: " / ")
        }
    }

    static func parseAutomationMode(_ automationmodetoolOutput: String) -> AutomationMode? {
        let text = automationmodetoolOutput.lowercased()
        if text.contains("does not require user authentication") { return .withoutAuthentication }
        if text.contains("requires user authentication") { return .requiresAuthentication }
        return nil
    }

    /// Entries of `networksetup -listallhardwareports`.
    static func parseHardwarePorts(_ networksetupOutput: String) -> [HardwarePort] {
        networksetupOutput.components(separatedBy: "\n\n").compactMap { block in
            let fields = block.split(separator: "\n").reduce(into: [String: String]()) { fields, line in
                let parts = line.split(separator: ":", maxSplits: 1)
                if parts.count == 2 { fields[String(parts[0])] = parts[1].trimmingCharacters(in: .whitespaces) }
            }
            guard let name = fields["Hardware Port"], let device = fields["Device"],
                let address = fields["Ethernet Address"]
            else { return nil }
            return HardwarePort(name: name, device: device, hardwareAddress: address)
        }
    }

    /// The `ether` address in `ifconfig <interface>` output.
    static func parseEtherAddress(_ ifconfigOutput: String) -> String? {
        for line in ifconfigOutput.split(separator: "\n") {
            let words = line.split(whereSeparator: \.isWhitespace)
            if words.count >= 2, words[0] == "ether" { return String(words[1]) }
        }
        return nil
    }

    /// The major version in a bundle name such as `iOS 27.2.simruntime`; `nil` for other platforms.
    static func parseIOSRuntimeMajorVersion(bundleName: String) -> Int? {
        let prefix = "iOS "
        guard bundleName.hasPrefix(prefix), bundleName.hasSuffix(".simruntime") else { return nil }
        let version = bundleName.dropFirst(prefix.count).dropLast(".simruntime".count)
        return version.split(separator: ".").first.flatMap { Int($0) }
    }

    static func parseDeviceName(devicePlist: Data) -> String? {
        let plist = try? PropertyListSerialization.propertyList(from: devicePlist, format: nil) as? [String: Any]
        return plist?["name"] as? String
    }

    static func parseMacUIPermissions(_ macuiOutput: String) throws -> MacUIPermissions {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(MacUIPermissions.self, from: Data(macuiOutput.utf8))
        } catch {
            throw DoctorProbeError("macui permissions printed unexpected output: \(error)")
        }
    }

    /// The signature kind in `codesign -dvv` output: `Signature=adhoc`, or the first (leaf) `Authority=` line and `TeamIdentifier=`.
    static func parseMacUISignature(_ codesignOutput: String) throws -> MacUISignature {
        let lines = codesignOutput.split(separator: "\n").map(String.init)
        if lines.contains("Signature=adhoc") { return .adHoc }
        guard let authority = value(ofLineStarting: "Authority=", in: lines) else {
            throw DoctorProbeError("codesign printed neither Signature=adhoc nor an Authority line; is macui unsigned?")
        }
        let team = value(ofLineStarting: "TeamIdentifier=", in: lines)
        return .identity(authority: authority, teamIdentifier: team == "not set" ? nil : team)
    }

    private static func value(ofLineStarting prefix: String, in lines: [String]) -> String? {
        lines.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    /// The rows of the fixed TCC query (tab-separated service, client, auth_value, time) whose client is `client`.
    static func parseTCCEntries(sqliteOutput: String, client: String) -> [TCCEntry] {
        parseTCCEntries(sqliteOutput: sqliteOutput, clients: [client])
    }

    static func parseTCCEntries(sqliteOutput: String, clients: [String]) -> [TCCEntry] {
        sqliteOutput.split(separator: "\n").compactMap { line in
            let fields = line.components(separatedBy: "\t")
            guard fields.count == 4, clients.contains(fields[1]), let authValue = Int(fields[2]) else { return nil }
            return TCCEntry(service: fields[0], authValue: authValue, lastModified: fields[3])
        }
    }

    static let screenCaptureApprovalsSubpath = "Library/Group Containers/group.com.apple.replayd/ScreenCaptureApprovals.plist"
    private static let privacyHintDateKey = "kScreenCapturePrivacyHintDate"

    /// The entry replayd keeps for `macui`; nil when it has none, also when replayd never wrote the file.
    static func readScreenCaptureApproval(of macui: String, homeDirectory: URL) throws -> ScreenCaptureApproval? {
        let file = homeDirectory.appending(path: screenCaptureApprovalsSubpath)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            return try parseScreenCaptureApproval(propertyList: Data(contentsOf: file), executablePath: macui)
        } catch {
            throw DoctorProbeError("cannot read \(file.path): \(describeForUser(error))")
        }
    }

    /// `ScreenCaptureApprovals.plist` maps each executable path to a dictionary with dates such as
    /// `kScreenCapturePrivacyHintDate`.
    static func parseScreenCaptureApproval(propertyList: Data, executablePath: String) throws -> ScreenCaptureApproval? {
        guard let approvals = try PropertyListSerialization.propertyList(from: propertyList, format: nil) as? [String: Any] else {
            throw DoctorProbeError("the property list is not a dictionary of executable paths")
        }
        guard let entry = approvals[executablePath] as? [String: Any] else { return nil }
        return ScreenCaptureApproval(privacyHintDate: entry[privacyHintDateKey] as? Date)
    }

    /// `/dev/disk5s1` becomes `/dev/disk5`; `nil` for anything that is not a disk device.
    static func wholeDiskDevice(ofMountDevice mountDevice: String) -> String? {
        let prefix = "/dev/disk"
        guard mountDevice.hasPrefix(prefix) else { return nil }
        let digits = mountDevice.dropFirst(prefix.count).prefix(while: \.isNumber)
        return digits.isEmpty ? nil : prefix + digits
    }

    /// The drive temperature in `smartctl -A` output, for NVMe (`Temperature: 37 Celsius`) and
    /// SATA (`194 Temperature_Celsius ... - 35 (Min/Max 20/45)`) drives.
    static func parseSmartctlTemperatureCelsius(_ smartctlOutput: String) -> Int? {
        for line in smartctlOutput.split(separator: "\n") {
            let words = line.split(separator: " ", omittingEmptySubsequences: true)
            if words.count >= 3, words[0] == "Temperature:", words[2] == "Celsius" { return Int(words[1]) }
            if words.count >= 10, words[1].hasSuffix("Temperature_Celsius") || words[1] == "Airflow_Temperature_Cel" {
                return Int(words[9])
            }
        }
        return nil
    }

    /// The time of the newest finished real nightly run in `gc.log`.
    static func parseLastNightlyCleanup(gcLog: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        return gcLog.split(separator: "\n")
            .filter { $0.contains(GarbageCollector.summaryMarker(schedule: .nightly, isDryRun: false)) }
            .compactMap { $0.split(separator: " ").first.flatMap { formatter.date(from: String($0)) } }
            .max()
    }

    /// The option field of an `authorized_keys` line: everything before the first space outside quotes.
    static func authorizedKeyOptions(of line: String) -> String {
        var isInsideQuotes = false
        var options = ""
        for character in line {
            if character == "\"" { isInsideQuotes.toggle() }
            if character == " " && !isInsideQuotes { break }
            options.append(character)
        }
        return options
    }
}
