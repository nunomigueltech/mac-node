import Foundation

struct GoldenDevice: Sendable, Equatable {
    /// Matched case-insensitively against `--device`.
    let keyword: String
    let modelName: String
    let deviceTypeIdentifier: String

    var deviceName: String { "mac-node golden \(modelName)" }
}

struct SimulatorPoolConfiguration: Sendable {
    /// Every device the pool deletes or creates must live under the real path of this directory.
    let allowedRoot: URL
    let deviceSetDirectory: URL
    /// True means every simctl call gets `--set <deviceSetDirectory>` right after "simctl".
    let passesSetArgument: Bool
    /// The first golden is the default device.
    let goldens: [GoldenDevice]
    let commandTimeoutSeconds: TimeInterval
    let bootTimeoutSeconds: TimeInterval

    /// iPhone 17 is the current standard (non-Pro) iPhone in Xcode 27.2: there is no plain iPhone 18 device type,
    /// and iPhone Duo needs its own device-specific runtime. iPad (A16) is the standard base iPad.
    /// The default device set is used because xcodebuild can only target default-set devices; the owner relocates
    /// it to /Volumes/Build/sims/Devices with a symlink. The alternative is a custom set:
    /// `deviceSetDirectory = /Volumes/Build/sims` with `passesSetArgument = true`.
    static let production = SimulatorPoolConfiguration(
        allowedRoot: URL(filePath: "/Volumes/Build/sims", directoryHint: .isDirectory),
        deviceSetDirectory: FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Developer/CoreSimulator/Devices", directoryHint: .isDirectory),
        passesSetArgument: false,
        goldens: [
            GoldenDevice(
                keyword: "iphone", modelName: "iPhone 17",
                deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-17"),
            GoldenDevice(
                keyword: "ipad", modelName: "iPad (A16)",
                deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPad-A16"),
        ],
        commandTimeoutSeconds: 60,
        bootTimeoutSeconds: 300
    )
}

enum PoolOwner: Equatable {
    case job(JobID)
    case session(SessionID)

    /// A copy whose owner is not alive is stale. A job lives while its runner lock is held, a session
    /// while its keeper holds `session.lock`.
    func isAlive(in paths: MacTestPaths) -> Bool {
        switch self {
        case .job(let id): JobStore(paths: paths).isRunnerAlive(id)
        case .session(let id): SessionStore(paths: paths).isKeeperAlive(id)
        }
    }
}

/// The name of a copy is the only record tying it to its slot and owner.
enum PoolCopyName {
    private static let prefixTokens = ["mac-node", "copy"]
    private static let jobToken = "job"
    private static let sessionToken = "session"

    static func make(slot: Resource, owner: PoolOwner) -> String {
        let ownerTokens: [String]
        switch owner {
        case .job(let id): ownerTokens = [jobToken, id.rawValue]
        case .session(let id): ownerTokens = [sessionToken, id.rawValue]
        }
        return (prefixTokens + [slot.rawValue] + ownerTokens).joined(separator: " ")
    }

    /// Only names of exactly the form `mac-node copy <slot> job <job id>` or
    /// `mac-node copy <slot> session <session id>` parse.
    static func parse(_ name: String) -> (slot: Resource, owner: PoolOwner)? {
        let tokens = name.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard tokens.count == prefixTokens.count + 3,
            Array(tokens.prefix(prefixTokens.count)) == prefixTokens,
            let slot = Resource(rawValue: tokens[2]), Resource.simSlots.contains(slot)
        else { return nil }
        switch tokens[3] {
        case jobToken: return JobID(validating: tokens[4]).map { (slot, .job($0)) }
        case sessionToken: return SessionID(validating: tokens[4]).map { (slot, .session($0)) }
        default: return nil
        }
    }
}

struct PooledSimulator: Equatable, Sendable {
    let udid: String
    let name: String
    let modelName: String
}

struct GoldenSetupResult: Equatable {
    enum Change: String, Equatable {
        case created
        case unchanged
        case replaced
    }

    let modelName: String
    let deviceName: String
    let udid: String
    let runtimeIdentifier: String
    let change: Change
}

enum SimulatorPoolError: Error, CustomStringConvertible {
    case deviceSetMissing(directory: URL)
    case deviceSetOutsideAllowedRoot(directory: URL, realPath: String, allowedRoot: URL)
    case allowedRootIsSymlink(allowedRoot: URL, realPath: String)
    case goldenOutsideDeviceSet(deviceName: String, udid: String, realSetPath: String)
    case simulatorServiceNotResponding(subcommand: String, seconds: Int)
    case simctlFailed(subcommand: String, exitStatus: Int32, standardError: String)
    case unexpectedSimctlOutput(subcommand: String)
    case noGenericRuntime
    case unknownDevice(requested: String, goldens: [GoldenDevice], runtimeIdentifier: String)
    case goldenMissing(deviceName: String, runtimeIdentifier: String)
    case refusedToErase(deviceName: String, udid: String, problem: String)

    var description: String {
        switch self {
        case .deviceSetMissing(let directory):
            "The simulator device set \(directory.path) does not exist. \(Self.setupAdvice)"
        case .deviceSetOutsideAllowedRoot(let directory, let realPath, let allowedRoot):
            "The simulator device set \(directory.path) resolves to \(realPath), which is not under "
                + "\(allowedRoot.path). The pool will not create or delete devices there. \(Self.setupAdvice)"
        case .allowedRootIsSymlink(let allowedRoot, let realPath):
            "The allowed simulator root \(allowedRoot.path) is a symlink to \(realPath); the pool will not use it"
        case .goldenOutsideDeviceSet(let deviceName, let udid, let realSetPath):
            "The outdated golden \"\(deviceName)\" (\(udid)) has its data outside the device set \(realSetPath); "
                + "the pool will not delete it. Remove it by hand, then run 'mac-run sims-setup' again."
        case .simulatorServiceNotResponding(let subcommand, let seconds):
            "The simulator service is not responding: simctl \(subcommand) did not finish within \(seconds) s. "
                + "builder's CoreSimulatorService may be stuck; it must be restarted before iOS jobs can run."
        case .simctlFailed(let subcommand, let exitStatus, let standardError):
            "simctl \(subcommand) failed with exit status \(exitStatus): \(standardError)"
        case .unexpectedSimctlOutput(let subcommand):
            "simctl \(subcommand) printed no device identifier"
        case .noGenericRuntime:
            "No available generic iOS simulator runtime is installed"
        case .unknownDevice(let requested, let goldens, let runtimeIdentifier):
            "Unknown simulator \"\(requested)\". Accepted values: iphone, ipad, "
                + goldens.map { "\"\($0.modelName)\"" }.joined(separator: ", ")
                + "; any model name supported by \(runtimeIdentifier) is also accepted. UDIDs are not accepted."
        case .goldenMissing(let deviceName, let runtimeIdentifier):
            "The golden simulator \"\(deviceName)\" does not exist on \(runtimeIdentifier); run 'mac-run sims-setup'"
        case .refusedToErase(let deviceName, let udid, let problem):
            "Refusing to erase \"\(deviceName)\" (\(udid)): \(problem)"
        }
    }

    private static let setupAdvice =
        "The owner must move builder's device set to /Volumes/Build/sims/Devices and allow "
        + "CoreSimulatorService to access /Volumes/Build (see docs/mac-run.md, \"Simulator pool\")."
}

struct SimulatorDeviceType: Equatable {
    let name: String
    let identifier: String
}

struct SimulatorRuntime: Equatable {
    let identifier: String
    let supportedDeviceTypes: [SimulatorDeviceType]
}

struct ListedSimulator: Equatable {
    let udid: String
    let name: String
    let state: String
    let dataPath: String?
    let runtimeIdentifier: String

    var isShutdown: Bool { state == "Shutdown" }
}

enum DeviceChoice: Equatable {
    case golden(GoldenDevice)
    /// A model with no golden: created fresh instead of cloned.
    case freshModel(SimulatorDeviceType)
}

/// Hands out booted simulator copies cloned from two golden devices and takes them back.
/// Every simctl call goes through `tools`, and no simctl call happens before the device set is
/// confirmed to live under the allowed root.
struct SimulatorPool {
    private static let standardErrorTailLength = 500
    private static let iOSRuntimePrefix = "com.apple.CoreSimulator.SimRuntime.iOS-"

    let configuration: SimulatorPoolConfiguration
    let tools: any ToolRunning
    let log: (String) -> Void
    let isOwnerAlive: (PoolOwner) -> Bool

    // MARK: Operations

    func checkOut(device requested: String?, slot: Resource, owner: PoolOwner) throws -> PooledSimulator {
        let realSetPath = try requireDeviceSetInsideAllowedRoot()
        let devices = try listDevices()
        try removeStaleCopies(among: devices, realSetPath: realSetPath)

        let runtime = try newestGenericRuntime()
        let choice = try Self.resolveDevice(requested, goldens: configuration.goldens, runtime: runtime)
        let copyName = PoolCopyName.make(slot: slot, owner: owner)
        let copy = try createCopy(named: copyName, for: choice, among: devices, on: runtime)

        do {
            try simctl(["bootstatus", copy.udid, "-b"], timeoutSeconds: configuration.bootTimeoutSeconds)
        } catch {
            log("Booting \(copy.name) (\(copy.udid)) failed; deleting it")
            deleteAfterFailedCheckOut(copy, realSetPath: realSetPath)
            throw error
        }
        log("Booted \(copy.name) (\(copy.udid))")
        return copy
    }

    /// Where the apps and test runners installed on `copy` run from.
    func appContainersDirectory(of copy: PooledSimulator) -> URL {
        configuration.deviceSetDirectory.appending(path: "\(copy.udid)/data/Containers", directoryHint: .isDirectory)
    }

    /// Never throws: a copy that cannot be removed is left for the next sweep.
    func checkIn(_ copy: PooledSimulator) {
        guard PoolCopyName.parse(copy.name) != nil else {
            log("Refusing to check in \"\(copy.name)\" (\(copy.udid)): it is not a pool copy")
            return
        }
        do {
            let realSetPath = try requireDeviceSetInsideAllowedRoot()
            try deleteCopyIfPresent(udid: copy.udid, realSetPath: realSetPath)
        } catch {
            log(
                "Could not remove \(copy.name) (\(copy.udid)): \(describeForUser(error)). "
                    + "The copy is left for the next sweep.")
        }
    }

    /// Wipes a copy's data and boots it again, for an iOS app reset. Refuses a device that is not named like a
    /// pool copy or whose data is not inside the device set, the same guards as deleting.
    func erase(_ copy: PooledSimulator) throws {
        let realSetPath = try requireDeviceSetInsideAllowedRoot()
        guard PoolCopyName.parse(copy.name) != nil else {
            throw SimulatorPoolError.refusedToErase(
                deviceName: copy.name, udid: copy.udid, problem: "it is not a pool copy")
        }
        guard let listed = try listDevices().first(where: { $0.udid == copy.udid }) else {
            throw SimulatorPoolError.refusedToErase(
                deviceName: copy.name, udid: copy.udid, problem: "it is not in the device set")
        }
        guard Self.isDataInside(realSetPath: realSetPath, dataPath: listed.dataPath) else {
            throw SimulatorPoolError.refusedToErase(
                deviceName: copy.name, udid: copy.udid,
                problem: "its data is not inside the device set \(realSetPath)")
        }
        do {
            try simctl(["shutdown", copy.udid])
        } catch SimulatorPoolError.simctlFailed {
            log("Shutting down \(copy.name) failed; it may already be shut down")
        }
        try simctl(["erase", copy.udid])
        try simctl(["bootstatus", copy.udid, "-b"], timeoutSeconds: configuration.bootTimeoutSeconds)
        log("Erased \(copy.name) (\(copy.udid))")
    }

    /// Returns the names of the copies removed.
    @discardableResult
    func removeStaleCopies() throws -> [String] {
        let realSetPath = try requireDeviceSetInsideAllowedRoot()
        return try removeStaleCopies(among: try listDevices(), realSetPath: realSetPath)
    }

    /// The only operation that deletes a golden: one on a runtime older than the newest generic one.
    func ensureGoldens() throws -> [GoldenSetupResult] {
        let realSetPath = try requireDeviceSetInsideAllowedRoot()
        let runtime = try newestGenericRuntime()
        let devices = try listDevices()
        return try configuration.goldens.map { golden in
            try ensureGolden(golden, among: devices, on: runtime, realSetPath: realSetPath)
        }
    }

    // MARK: Pure parsing and resolution

    static func parseDevices(fromListOutput output: Data) throws -> [ListedSimulator] {
        struct DeviceList: Decodable {
            struct Device: Decodable {
                let udid: String
                let name: String
                let state: String
                let dataPath: String?
            }
            let devices: [String: [Device]]
        }
        let list = try JSONDecoder().decode(DeviceList.self, from: output)
        return list.devices.flatMap { runtimeIdentifier, devices in
            devices.map {
                ListedSimulator(
                    udid: $0.udid, name: $0.name, state: $0.state, dataPath: $0.dataPath,
                    runtimeIdentifier: runtimeIdentifier)
            }
        }
    }

    /// The newest available generic iOS runtime; device-specific runtimes such as `...iOS-27-2-iPhone19-4` never count.
    static func parseNewestGenericRuntime(fromListOutput output: Data) throws -> SimulatorRuntime {
        struct RuntimeList: Decodable {
            struct Runtime: Decodable {
                struct DeviceType: Decodable {
                    let name: String
                    let identifier: String
                }
                let identifier: String
                let isAvailable: Bool
                let supportedDeviceTypes: [DeviceType]
            }
            let runtimes: [Runtime]
        }
        let list = try JSONDecoder().decode(RuntimeList.self, from: output)
        let newest = list.runtimes
            .filter { $0.isAvailable && !runtimeVersion(of: $0.identifier).isEmpty }
            .max { runtimeVersion(of: $0.identifier).lexicographicallyPrecedes(runtimeVersion(of: $1.identifier)) }
        guard let newest else { throw SimulatorPoolError.noGenericRuntime }
        return SimulatorRuntime(
            identifier: newest.identifier,
            supportedDeviceTypes: newest.supportedDeviceTypes.map {
                SimulatorDeviceType(name: $0.name, identifier: $0.identifier)
            })
    }

    /// Numeric version of a generic iOS runtime identifier such as `...SimRuntime.iOS-27-2`.
    /// Empty for other platforms and for device-specific runtimes (`...iOS-27-2-iPhone19-4`).
    private static func runtimeVersion(of runtimeIdentifier: String) -> [Int] {
        guard runtimeIdentifier.hasPrefix(iOSRuntimePrefix) else { return [] }
        let components = runtimeIdentifier.dropFirst(iOSRuntimePrefix.count)
            .split(separator: "-", omittingEmptySubsequences: false)
        let numbers = components.compactMap { Int($0) }
        return numbers.count == components.count ? numbers : []
    }

    static func resolveDevice(
        _ requested: String?, goldens: [GoldenDevice], runtime: SimulatorRuntime
    ) throws -> DeviceChoice {
        guard let requested else { return .golden(goldens[0]) }
        if let golden = goldens.first(where: {
            $0.keyword == requested.lowercased() || $0.modelName == requested
        }) {
            return .golden(golden)
        }
        if let deviceType = runtime.supportedDeviceTypes.first(where: { $0.name == requested }) {
            return .freshModel(deviceType)
        }
        throw SimulatorPoolError.unknownDevice(
            requested: requested, goldens: goldens, runtimeIdentifier: runtime.identifier)
    }

    // MARK: Device set location

    /// Returns the real path of the device set once it is known to be inside the allowed root.
    @discardableResult
    private func requireDeviceSetInsideAllowedRoot() throws -> String {
        let realRootPath = configuration.allowedRoot.resolvingSymlinksInPath().path
        guard realRootPath == configuration.allowedRoot.standardizedFileURL.path else {
            throw SimulatorPoolError.allowedRootIsSymlink(allowedRoot: configuration.allowedRoot, realPath: realRootPath)
        }
        let setDirectory = configuration.deviceSetDirectory
        guard FileManager.default.fileExists(atPath: setDirectory.path) else {
            throw SimulatorPoolError.deviceSetMissing(directory: setDirectory)
        }
        let realSetPath = setDirectory.resolvingSymlinksInPath().path
        guard Self.isPath(realSetPath, insideOrEqualTo: realRootPath) else {
            throw SimulatorPoolError.deviceSetOutsideAllowedRoot(
                directory: setDirectory, realPath: realSetPath, allowedRoot: configuration.allowedRoot)
        }
        return realSetPath
    }

    private static func isDataInside(realSetPath: String, dataPath: String?) -> Bool {
        guard let dataPath else { return false }
        return isPath(URL(filePath: dataPath).resolvingSymlinksInPath().path, insideOrEqualTo: realSetPath)
    }

    private static func isPath(_ path: String, insideOrEqualTo directoryPath: String) -> Bool {
        path == directoryPath || path.hasPrefix(directoryPath + "/")
    }

    // MARK: simctl

    /// Runs `xcrun simctl` on the pool's device set and returns its trimmed standard output.
    /// `environment` is added to the child's (for example `SIMCTL_CHILD_` variables for `simctl launch`).
    @discardableResult
    func simctl(
        _ subcommand: [String], timeoutSeconds: TimeInterval? = nil, environment: [String: String] = [:]
    ) throws -> String {
        let setArguments = configuration.passesSetArgument ? ["--set", configuration.deviceSetDirectory.path] : []
        let subcommandName = subcommand[0]
        let output: ProcessOutput
        do {
            output = try tools.run(
                XcodebuildInvocation.xcrunPath, ["simctl"] + setArguments + subcommand,
                currentDirectory: nil, timeoutSeconds: timeoutSeconds ?? configuration.commandTimeoutSeconds,
                additionalEnvironment: environment)
        } catch ProcessRunnerError.timedOut(_, _, let seconds) {
            throw SimulatorPoolError.simulatorServiceNotResponding(
                subcommand: subcommandName, seconds: Int(seconds.rounded(.up)))
        }
        guard output.exitStatus == 0 else {
            let standardError = String(decoding: output.standardError, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw SimulatorPoolError.simctlFailed(
                subcommand: subcommandName, exitStatus: output.exitStatus,
                standardError: String(standardError.suffix(Self.standardErrorTailLength)))
        }
        return String(decoding: output.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func listDevices() throws -> [ListedSimulator] {
        try Self.parseDevices(fromListOutput: Data(try simctl(["list", "devices", "-j"]).utf8))
    }

    private func newestGenericRuntime() throws -> SimulatorRuntime {
        try Self.parseNewestGenericRuntime(fromListOutput: Data(try simctl(["list", "runtimes", "-j"]).utf8))
    }

    /// Returns the new device's udid.
    private func createDevice(named name: String, deviceTypeIdentifier: String, runtimeIdentifier: String) throws -> String {
        let udid = try simctl(["create", name, deviceTypeIdentifier, runtimeIdentifier])
        guard !udid.isEmpty else { throw SimulatorPoolError.unexpectedSimctlOutput(subcommand: "create") }
        return udid
    }

    // MARK: Check out

    private func createCopy(
        named copyName: String, for choice: DeviceChoice, among devices: [ListedSimulator], on runtime: SimulatorRuntime
    ) throws -> PooledSimulator {
        switch choice {
        case .golden(let golden):
            let goldenSimulator = devices.first {
                $0.name == golden.deviceName && $0.runtimeIdentifier == runtime.identifier
            }
            guard let goldenSimulator else {
                throw SimulatorPoolError.goldenMissing(deviceName: golden.deviceName, runtimeIdentifier: runtime.identifier)
            }
            let udid = try simctl(["clone", goldenSimulator.udid, copyName])
            guard !udid.isEmpty else { throw SimulatorPoolError.unexpectedSimctlOutput(subcommand: "clone") }
            log("Cloned \(golden.deviceName) as \(copyName) (\(udid))")
            return PooledSimulator(udid: udid, name: copyName, modelName: golden.modelName)
        case .freshModel(let deviceType):
            let udid = try createDevice(
                named: copyName, deviceTypeIdentifier: deviceType.identifier, runtimeIdentifier: runtime.identifier)
            log("Created \(deviceType.name) as \(copyName) (\(udid))")
            return PooledSimulator(udid: udid, name: copyName, modelName: deviceType.name)
        }
    }

    private func deleteAfterFailedCheckOut(_ copy: PooledSimulator, realSetPath: String) {
        do {
            try deleteCopyIfPresent(udid: copy.udid, realSetPath: realSetPath)
        } catch {
            log("Could not delete \(copy.name) (\(copy.udid)): \(describeForUser(error)). It is left for the next sweep.")
        }
    }

    // MARK: Deleting copies

    @discardableResult
    private func removeStaleCopies(among devices: [ListedSimulator], realSetPath: String) throws -> [String] {
        let staleCopies = devices.filter { device in
            guard let copyName = PoolCopyName.parse(device.name) else { return false }
            return !isOwnerAlive(copyName.owner)
        }
        var removedNames: [String] = []
        for copy in staleCopies {
            do {
                guard try deleteCopy(copy, realSetPath: realSetPath) else { continue }
            } catch let failure as SimulatorPoolError {
                guard case .simctlFailed = failure else { throw failure }
                log("Could not remove stale \(copy.name) (\(copy.udid)): \(failure); left for the next sweep")
                continue
            }
            log("Removed stale \(copy.name) (\(copy.udid))")
            removedNames.append(copy.name)
        }
        return removedNames
    }

    private func deleteCopyIfPresent(udid: String, realSetPath: String) throws {
        guard let copy = try listDevices().first(where: { $0.udid == udid }) else {
            log("Simulator \(udid) is already gone")
            return
        }
        if try deleteCopy(copy, realSetPath: realSetPath) {
            log("Deleted \(copy.name) (\(copy.udid))")
        }
    }

    /// Only a device named like a pool copy is ever deleted here, so a golden never is.
    /// Returns whether the copy was deleted; a refused one is logged and left alone.
    private func deleteCopy(_ copy: ListedSimulator, realSetPath: String) throws -> Bool {
        guard PoolCopyName.parse(copy.name) != nil else {
            log("Refusing to delete \"\(copy.name)\" (\(copy.udid)): it is not a pool copy")
            return false
        }
        guard Self.isDataInside(realSetPath: realSetPath, dataPath: copy.dataPath) else {
            log("Refusing to delete \(copy.name) (\(copy.udid)): its data is not inside the device set \(realSetPath)")
            return false
        }
        try deleteDevice(copy)
        return true
    }

    /// A device that vanished meanwhile, for example removed by a concurrent sweep, counts as deleted.
    private func deleteDevice(_ device: ListedSimulator) throws {
        if !device.isShutdown {
            do {
                try simctl(["shutdown", device.udid])
            } catch SimulatorPoolError.simctlFailed {
                log("Shutting down \(device.name) failed; it may already be shut down")
            }
        }
        do {
            try simctl(["delete", device.udid])
        } catch let failure as SimulatorPoolError {
            guard case .simctlFailed = failure else { throw failure }
            let isStillListed = try listDevices().contains { $0.udid == device.udid }
            if isStillListed { throw failure }
        }
    }

    // MARK: Goldens

    private func ensureGolden(
        _ golden: GoldenDevice, among devices: [ListedSimulator], on runtime: SimulatorRuntime, realSetPath: String
    ) throws -> GoldenSetupResult {
        let namesakes = devices.filter { $0.name == golden.deviceName }
        if let current = namesakes.first(where: { $0.runtimeIdentifier == runtime.identifier }) {
            if !current.isShutdown {
                try simctl(["shutdown", current.udid])
                log("\(golden.deviceName) (\(current.udid)) was booted by an interrupted setup; shut it down")
            }
            log("\(golden.deviceName) is up to date (\(current.udid))")
            return goldenResult(golden, udid: current.udid, runtime: runtime, change: .unchanged)
        }
        for outdated in namesakes {
            guard Self.isDataInside(realSetPath: realSetPath, dataPath: outdated.dataPath) else {
                throw SimulatorPoolError.goldenOutsideDeviceSet(
                    deviceName: outdated.name, udid: outdated.udid, realSetPath: realSetPath)
            }
            try deleteDevice(outdated)
            log("Deleted \(outdated.name) (\(outdated.udid)) on \(outdated.runtimeIdentifier)")
        }
        let udid = try createDevice(
            named: golden.deviceName, deviceTypeIdentifier: golden.deviceTypeIdentifier,
            runtimeIdentifier: runtime.identifier)
        log("Created \(golden.deviceName) (\(udid)); warming it up")
        try simctl(["bootstatus", udid, "-b"], timeoutSeconds: configuration.bootTimeoutSeconds)
        try simctl(["shutdown", udid])
        return goldenResult(golden, udid: udid, runtime: runtime, change: namesakes.isEmpty ? .created : .replaced)
    }

    private func goldenResult(
        _ golden: GoldenDevice, udid: String, runtime: SimulatorRuntime, change: GoldenSetupResult.Change
    ) -> GoldenSetupResult {
        GoldenSetupResult(
            modelName: golden.modelName, deviceName: golden.deviceName, udid: udid,
            runtimeIdentifier: runtime.identifier, change: change)
    }
}
