import Foundation
import Testing

@testable import MacRunCore

private let newestRuntime = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
private let duoRuntime = "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4"
private let olderRuntime = "com.apple.CoreSimulator.SimRuntime.iOS-26-0"

private let runtimeListJSON = """
    {"runtimes": [
      {"identifier": "\(olderRuntime)", "isAvailable": true,
       "supportedDeviceTypes": [{"name": "iPhone 17", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17"}]},
      {"identifier": "\(duoRuntime)", "isAvailable": true,
       "supportedDeviceTypes": [{"name": "iPhone Duo", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"}]},
      {"identifier": "\(newestRuntime)", "isAvailable": true,
       "supportedDeviceTypes": [
         {"name": "iPhone 17", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17"},
         {"name": "iPad (A16)", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPad-A16"},
         {"name": "iPhone 16e", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-16e"}]},
      {"identifier": "com.apple.CoreSimulator.SimRuntime.watchOS-27-2", "isAvailable": true, "supportedDeviceTypes": []}
    ]}
    """

private let aliveJob = JobID(validating: "20261214-093000-a1b2c3")!
private let deadJob = JobID(validating: "20261214-080000-deadbe")!

private struct SimctlCall: Equatable {
    let arguments: [String]
    let timeoutSeconds: TimeInterval?
}

private struct FakeSimulator {
    let udid: String
    let name: String
    let runtimeIdentifier: String
    var state: String
    let dataPath: String
}

/// Answers `simctl` from scripted device state and records every call.
private final class FakeSimctl: ToolRunning, @unchecked Sendable {
    private let stateLock = NSLock()
    private var simulators: [FakeSimulator] = []
    private var recordedCalls: [SimctlCall] = []
    private var nextUDIDNumber = 1
    private let dataDirectory: URL
    var failingSubcommands: Set<String> = []
    var hangingSubcommands: Set<String> = []
    /// `simctl delete` of these devices fails although they exist.
    var undeletableUDIDs: Set<String> = []

    init(dataDirectory: URL) {
        self.dataDirectory = dataDirectory
    }

    var calls: [SimctlCall] { stateLock.withLock { recordedCalls } }
    var devices: [FakeSimulator] { stateLock.withLock { simulators } }

    /// Subcommands with their arguments, without `simctl` and `--set <dir>`.
    var subcommands: [[String]] { calls.map { Self.subcommand(of: $0.arguments) } }

    @discardableResult
    func add(name: String, runtime: String = newestRuntime, state: String = "Shutdown", dataPath: String? = nil) -> String {
        stateLock.withLock {
            let udid = makeUDID()
            simulators.append(
                FakeSimulator(
                    udid: udid, name: name, runtimeIdentifier: runtime, state: state,
                    dataPath: dataPath ?? dataDirectory.appending(path: udid).path))
            return udid
        }
    }

    func run(
        _ executablePath: String, _ arguments: [String], currentDirectory: URL?, timeoutSeconds: TimeInterval?,
        additionalEnvironment: [String: String]
    ) throws -> ProcessOutput {
        stateLock.lock()
        defer { stateLock.unlock() }
        recordedCalls.append(SimctlCall(arguments: arguments, timeoutSeconds: timeoutSeconds))
        let subcommand = Self.subcommand(of: arguments)
        if hangingSubcommands.contains(subcommand[0]) {
            throw ProcessRunnerError.timedOut(
                executablePath: executablePath, arguments: arguments, seconds: timeoutSeconds ?? 0)
        }
        if failingSubcommands.contains(subcommand[0]) {
            return ProcessOutput(exitStatus: 1, standardOutput: Data(), standardError: Data("scripted failure".utf8))
        }
        return answer(to: subcommand)
    }

    func runAppendingOutput(
        _ executablePath: String, _ arguments: [String], currentDirectory: URL?, logFile: URL,
        timeoutSeconds: TimeInterval?,
        additionalEnvironment: [String: String], onLaunch: (@Sendable (Int32) -> Void)?
    ) throws -> Int32 {
        Issue.record("The pool must not append output")
        return 0
    }

    private static func subcommand(of arguments: [String]) -> [String] {
        var rest = Array(arguments.dropFirst())
        if rest.first == "--set" { rest.removeFirst(2) }
        return rest
    }

    private func makeUDID() -> String {
        defer { nextUDIDNumber += 1 }
        return "UDID-\(nextUDIDNumber)"
    }

    private func answer(to subcommand: [String]) -> ProcessOutput {
        switch subcommand[0] {
        case "list" where subcommand[1] == "devices": return success(devicesJSON())
        case "list": return success(runtimeListJSON)
        case "clone":
            let source = simulators.first { $0.udid == subcommand[1] }!
            return success(insert(name: subcommand[2], runtime: source.runtimeIdentifier))
        case "create": return success(insert(name: subcommand[1], runtime: subcommand[3]))
        case "bootstatus": return updateState(of: subcommand[1], to: "Booted")
        case "shutdown": return updateState(of: subcommand[1], to: "Shutdown")
        case "erase": return updateState(of: subcommand[1], to: "Shutdown")
        case "delete":
            if undeletableUDIDs.contains(subcommand[1]) {
                return ProcessOutput(exitStatus: 1, standardOutput: Data(), standardError: Data("in use".utf8))
            }
            guard simulators.contains(where: { $0.udid == subcommand[1] }) else {
                return ProcessOutput(exitStatus: 1, standardOutput: Data(), standardError: Data("Invalid device".utf8))
            }
            simulators.removeAll { $0.udid == subcommand[1] }
            return success("")
        default:
            Issue.record("Unexpected simctl subcommand \(subcommand)")
            return success("")
        }
    }

    private func insert(name: String, runtime: String) -> String {
        let udid = makeUDID()
        simulators.append(
            FakeSimulator(
                udid: udid, name: name, runtimeIdentifier: runtime, state: "Shutdown",
                dataPath: dataDirectory.appending(path: udid).path))
        return udid + "\n"
    }

    private func updateState(of udid: String, to state: String) -> ProcessOutput {
        if let index = simulators.firstIndex(where: { $0.udid == udid }) { simulators[index].state = state }
        return success("")
    }

    private func success(_ output: String) -> ProcessOutput {
        ProcessOutput(exitStatus: 0, standardOutput: Data(output.utf8), standardError: Data())
    }

    private func devicesJSON() -> String {
        let byRuntime = Dictionary(grouping: simulators, by: \.runtimeIdentifier).map { runtime, simulators in
            let entries = simulators.map {
                """
                {"udid": "\($0.udid)", "name": "\($0.name)", "state": "\($0.state)", \
                "isAvailable": true, "dataPath": "\($0.dataPath)"}
                """
            }
            return "\"\(runtime)\": [\(entries.joined(separator: ","))]"
        }
        return "{\"devices\": {\(byRuntime.joined(separator: ","))}}"
    }
}

private final class PoolHarness {
    let root: URL
    let allowedRoot: URL
    let setDirectory: URL
    let simctl: FakeSimctl
    var logLines: [String] = []
    var liveJobs: [JobID] = [aliveJob]

    /// `makeSetDirectory` receives the allowed root and returns where the device set lives; by default inside it.
    init(passesSetArgument: Bool = false, makeSetDirectory: ((URL) throws -> URL)? = nil) throws {
        root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        allowedRoot = root.appending(path: "sims", directoryHint: .isDirectory)
        setDirectory = try makeSetDirectory?(allowedRoot)
            ?? allowedRoot.appending(path: "Devices", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: setDirectory, withIntermediateDirectories: true)
        simctl = FakeSimctl(dataDirectory: setDirectory)
        configuration = SimulatorPoolConfiguration(
            allowedRoot: allowedRoot, deviceSetDirectory: setDirectory, passesSetArgument: passesSetArgument,
            goldens: SimulatorPoolConfiguration.production.goldens,
            commandTimeoutSeconds: 11, bootTimeoutSeconds: 22)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    let configuration: SimulatorPoolConfiguration

    var pool: SimulatorPool {
        SimulatorPool(
            configuration: configuration, tools: simctl, log: { self.logLines.append($0) },
            isOwnerAlive: { owner in
                guard case .job(let id) = owner else { return false }
                return self.liveJobs.contains(id)
            })
    }

    func addGoldens(runtime: String = newestRuntime) {
        for golden in configuration.goldens { simctl.add(name: golden.deviceName, runtime: runtime) }
    }

    func names() -> [String] { simctl.devices.map(\.name) }
}

@Suite struct SimulatorPoolTests {
    private let copyName = "mac-node copy sim-slot-1 job 20261214-093000-a1b2c3"

    // MARK: Copy names

    @Test func copyNameRoundTrips() throws {
        let name = PoolCopyName.make(slot: .simSlot2, owner: .job(aliveJob))

        #expect(name == "mac-node copy sim-slot-2 job 20261214-093000-a1b2c3")
        let parsed = try #require(PoolCopyName.parse(name))
        #expect(parsed.slot == .simSlot2)
        #expect(parsed.owner == .job(aliveJob))
    }

    @Test(arguments: [
        "mac-node golden iPhone 17",
        "iPhone 17",
        "mac-node copy build job 20261214-093000-a1b2c3",
        "mac-node copy sim-slot-1 job 2026-093000-a1b2c3",
        "mac-node copy sim-slot-1 job 20261214-093000-A1B2C3",
        "mac-node copy sim-slot-1 job 20261214-093000-a1b2c3 extra",
        "mac-node copy sim-slot-1 session 2026-093000-a1b2c3",
        "mac-node copy sim-slot-1 session 20261214-093000-A1B2C3",
        "mac-node copy sim-slot-1 session 20261214-093000-a1b2c3 extra",
        "mac-node copy sim-slot-1 sessions 20261214-093000-a1b2c3",
        "mac-node copy build session 20261214-093000-a1b2c3",
        "mac-node  copy sim-slot-1 job 20261214-093000-a1b2c3",
        "",
    ])
    func copyNameParserRejectsEverythingElse(name: String) {
        #expect(PoolCopyName.parse(name) == nil)
    }

    @Test func sessionCopyNameRoundTrips() throws {
        let session = try #require(SessionID(validating: "20261214-093000-a1b2c3"))

        let name = PoolCopyName.make(slot: .simSlot1, owner: .session(session))

        #expect(name == "mac-node copy sim-slot-1 session 20261214-093000-a1b2c3")
        let parsed = try #require(PoolCopyName.parse(name))
        #expect(parsed.slot == .simSlot1)
        #expect(parsed.owner == .session(session))
    }

    @Test func jobAndSessionCopyNamesWithTheSameIdAreDifferentOwners() throws {
        let sessionCopy = try #require(PoolCopyName.parse("mac-node copy sim-slot-1 session 20261214-093000-a1b2c3"))
        let jobCopy = try #require(PoolCopyName.parse("mac-node copy sim-slot-1 job 20261214-093000-a1b2c3"))

        #expect(sessionCopy.owner != jobCopy.owner)
    }

    @Test func aSessionCopyIsAliveWhileItsKeeperHoldsTheSessionLock() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makeTestPaths(root: root)
        let session = try #require(SessionID(validating: "20261214-093000-a1b2c3"))
        try FileManager.default.createDirectory(at: paths.sessionDirectory(id: session.rawValue), withIntermediateDirectories: true)
        let store = SessionStore(paths: paths)
        #expect(!PoolOwner.session(session).isAlive(in: paths))

        let lock = try #require(try LockAcquisition.tryAcquire(store.sessionLock(for: session), holder: nil))
        defer { lock.release() }

        #expect(PoolOwner.session(session).isAlive(in: paths))
    }

    // MARK: Device resolution

    private func resolve(_ requested: String?) throws -> DeviceChoice {
        let runtime = try SimulatorPool.parseNewestGenericRuntime(fromListOutput: Data(runtimeListJSON.utf8))
        return try SimulatorPool.resolveDevice(
            requested, goldens: SimulatorPoolConfiguration.production.goldens, runtime: runtime)
    }

    private let iPhoneGolden = SimulatorPoolConfiguration.production.goldens[0]
    private let iPadGolden = SimulatorPoolConfiguration.production.goldens[1]

    @Test func resolvesDefaultAndKeywordsToGoldens() throws {
        #expect(try resolve(nil) == .golden(iPhoneGolden))
        #expect(try resolve("IPHONE") == .golden(iPhoneGolden))
        #expect(try resolve("ipad") == .golden(iPadGolden))
        #expect(try resolve("iPad (A16)") == .golden(iPadGolden))
    }

    @Test func resolvesOtherSupportedModelToFreshDevice() throws {
        let choice = try resolve("iPhone 16e")

        #expect(
            choice
                == .freshModel(
                    SimulatorDeviceType(
                        name: "iPhone 16e", identifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-16e")))
    }

    @Test func rejectsUnknownModelsAndListsAcceptedValues() {
        for requested in ["Nokia 3310", "UDID-1", "iPhone Duo"] {
            do {
                _ = try resolve(requested)
                Issue.record("\(requested) was accepted")
            } catch {
                let message = describeForUser(error)
                #expect(message.contains("iphone, ipad"))
                #expect(message.contains("\"iPad (A16)\""))
                #expect(message.contains("any model name supported by \(newestRuntime)"))
            }
        }
    }

    @Test func newestGenericRuntimeIgnoresDeviceSpecificRuntimes() throws {
        let runtime = try SimulatorPool.parseNewestGenericRuntime(fromListOutput: Data(runtimeListJSON.utf8))

        #expect(runtime.identifier == newestRuntime)
    }

    @Test func newestGenericRuntimeComparesVersionsNumerically() throws {
        let list = """
            {"runtimes": [
              {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-9-3", "isAvailable": true, "supportedDeviceTypes": []},
              {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-18-1", "isAvailable": true, "supportedDeviceTypes": []}
            ]}
            """

        let runtime = try SimulatorPool.parseNewestGenericRuntime(fromListOutput: Data(list.utf8))

        #expect(runtime.identifier == "com.apple.CoreSimulator.SimRuntime.iOS-18-1")
    }

    // MARK: Check out

    @Test func checkOutClonesGoldenAndBootsIt() throws {
        let harness = try PoolHarness()
        harness.addGoldens()

        let copy = try harness.pool.checkOut(device: nil, slot: .simSlot1, owner: .job(aliveJob))

        #expect(copy.name == copyName)
        #expect(copy.modelName == "iPhone 17")
        #expect(harness.simctl.devices.first { $0.udid == copy.udid }?.state == "Booted")
        let clone = try #require(harness.simctl.subcommands.first { $0.first == "clone" })
        #expect(clone == ["clone", "UDID-1", copyName])
        #expect(harness.logLines.contains { $0.hasPrefix("Cloned mac-node golden iPhone 17 as \(copyName)") })
        #expect(harness.logLines.contains { $0.hasPrefix("Booted \(copyName)") })
    }

    @Test func checkOutUsesBootTimeoutOnlyForBoot() throws {
        let harness = try PoolHarness()
        harness.addGoldens()

        _ = try harness.pool.checkOut(device: nil, slot: .simSlot1, owner: .job(aliveJob))

        for call in harness.simctl.calls {
            let isBoot = call.arguments.contains("bootstatus")
            #expect(call.timeoutSeconds == (isBoot ? 22 : 11))
        }
    }

    @Test func checkOutPassesSetArgumentOnlyWhenConfigured() throws {
        let withSet = try PoolHarness(passesSetArgument: true)
        withSet.addGoldens()
        let withoutSet = try PoolHarness()
        withoutSet.addGoldens()

        _ = try withSet.pool.checkOut(device: nil, slot: .simSlot1, owner: .job(aliveJob))
        _ = try withoutSet.pool.checkOut(device: nil, slot: .simSlot1, owner: .job(aliveJob))

        for call in withSet.simctl.calls {
            #expect(Array(call.arguments.prefix(3)) == ["simctl", "--set", withSet.setDirectory.path])
        }
        for call in withoutSet.simctl.calls {
            #expect(!call.arguments.contains("--set"))
        }
    }

    @Test func checkOutCreatesFreshDeviceForNonGoldenModel() throws {
        let harness = try PoolHarness()
        harness.addGoldens()

        let copy = try harness.pool.checkOut(device: "iPhone 16e", slot: .simSlot1, owner: .job(aliveJob))

        #expect(copy.modelName == "iPhone 16e")
        let create = try #require(harness.simctl.subcommands.first { $0.first == "create" })
        #expect(create == ["create", copyName, "com.apple.CoreSimulator.SimDeviceType.iPhone-16e", newestRuntime])
    }

    @Test func checkOutWithoutGoldenFailsAndMentionsSimsSetup() throws {
        let harness = try PoolHarness()

        do {
            _ = try harness.pool.checkOut(device: nil, slot: .simSlot1, owner: .job(aliveJob))
            Issue.record("checkOut succeeded without a golden")
        } catch {
            #expect(describeForUser(error).contains("mac-run sims-setup"))
        }
    }

    @Test func checkOutDeletesTheNewCopyWhenBootFails() throws {
        let harness = try PoolHarness()
        harness.addGoldens()
        harness.simctl.failingSubcommands = ["bootstatus"]

        #expect(throws: SimulatorPoolError.self) {
            try harness.pool.checkOut(device: nil, slot: .simSlot1, owner: .job(aliveJob))
        }

        #expect(!harness.names().contains(copyName))
        #expect(harness.simctl.subcommands.contains { $0.first == "delete" })
    }

    // MARK: Stale copies

    @Test func checkOutRemovesCopiesOfDeadOwnersKeepsLiveOnesAndGoldens() throws {
        let harness = try PoolHarness()
        harness.addGoldens()
        let deadName = PoolCopyName.make(slot: .simSlot2, owner: .job(deadJob))
        let liveName = PoolCopyName.make(slot: .simSlot2, owner: .job(aliveJob))
        harness.simctl.add(name: deadName, state: "Booted")
        harness.simctl.add(name: liveName)

        _ = try harness.pool.checkOut(device: nil, slot: .simSlot1, owner: .job(aliveJob))

        #expect(!harness.names().contains(deadName))
        #expect(harness.names().contains(liveName))
        for golden in harness.configuration.goldens { #expect(harness.names().contains(golden.deviceName)) }
        #expect(harness.simctl.subcommands.contains { $0 == ["shutdown", "UDID-3"] })
    }

    @Test func removeStaleCopiesReturnsRemovedNamesAndNeverTouchesOtherDevices() throws {
        let harness = try PoolHarness()
        harness.addGoldens()
        harness.simctl.add(name: "iPhone 17 (mine)")
        let deadName = PoolCopyName.make(slot: .simSlot1, owner: .job(deadJob))
        harness.simctl.add(name: deadName)

        let removed = try harness.pool.removeStaleCopies()

        #expect(removed == [deadName])
        #expect(harness.names().count == 3)
    }

    @Test func removeStaleCopiesLeavesCopyWhoseDataIsOutsideTheSet() throws {
        let harness = try PoolHarness()
        let deadName = PoolCopyName.make(slot: .simSlot1, owner: .job(deadJob))
        harness.simctl.add(name: deadName, dataPath: "/somewhere/else/data")

        let removed = try harness.pool.removeStaleCopies()

        #expect(removed.isEmpty)
        #expect(harness.names() == [deadName])
        #expect(!harness.simctl.subcommands.contains { $0.first == "delete" })
    }

    @Test func checkOutSweepContinuesPastACopyThatCannotBeDeleted() throws {
        let harness = try PoolHarness()
        harness.addGoldens()
        let firstDeadName = PoolCopyName.make(slot: .simSlot1, owner: .job(deadJob))
        let secondDeadName = PoolCopyName.make(slot: .simSlot2, owner: .job(deadJob))
        let stuckUDID = harness.simctl.add(name: firstDeadName)
        harness.simctl.add(name: secondDeadName)
        harness.simctl.undeletableUDIDs = [stuckUDID]

        let copy = try harness.pool.checkOut(device: nil, slot: .simSlot1, owner: .job(aliveJob))

        #expect(copy.name == copyName)
        #expect(harness.names().contains(firstDeadName))
        #expect(!harness.names().contains(secondDeadName))
        #expect(
            harness.logLines.contains {
                $0.hasPrefix("Could not remove stale \(firstDeadName) (\(stuckUDID)): ")
                    && $0.hasSuffix("; left for the next sweep")
            })
    }

    @Test func checkOutSweepStillFailsWhenTheServiceTimesOutDuringDelete() throws {
        let harness = try PoolHarness()
        harness.addGoldens()
        harness.simctl.add(name: PoolCopyName.make(slot: .simSlot2, owner: .job(deadJob)))
        harness.simctl.hangingSubcommands = ["delete"]

        do {
            _ = try harness.pool.checkOut(device: nil, slot: .simSlot1, owner: .job(aliveJob))
            Issue.record("checkOut succeeded against a hanging service")
        } catch {
            #expect(describeForUser(error).contains("The simulator service is not responding"))
        }
    }

    // MARK: Erase

    private let sessionCopyName = "mac-node copy sim-slot-1 session 20261214-093000-a1b2c3"

    @Test func eraseShutsDownErasesAndBootsAgain() throws {
        let harness = try PoolHarness()
        let udid = harness.simctl.add(name: sessionCopyName, state: "Booted")

        try harness.pool.erase(PooledSimulator(udid: udid, name: sessionCopyName, modelName: "iPhone 17"))

        #expect(harness.simctl.subcommands.suffix(3) == [["shutdown", udid], ["erase", udid], ["bootstatus", udid, "-b"]])
        #expect(harness.simctl.calls.last?.timeoutSeconds == 22)
        #expect(harness.simctl.devices.first { $0.udid == udid }?.state == "Booted")
    }

    @Test func eraseContinuesWhenShutdownFailsBecauseTheDeviceIsShutDown() throws {
        let harness = try PoolHarness()
        let udid = harness.simctl.add(name: sessionCopyName)
        harness.simctl.failingSubcommands = ["shutdown"]

        try harness.pool.erase(PooledSimulator(udid: udid, name: sessionCopyName, modelName: "iPhone 17"))

        #expect(harness.simctl.subcommands.map { $0[0] }.suffix(2) == ["erase", "bootstatus"])
    }

    @Test func eraseRefusesAGolden() throws {
        let harness = try PoolHarness()
        harness.addGoldens()
        let golden = try #require(harness.simctl.devices.first)

        #expect(throws: SimulatorPoolError.self) {
            try harness.pool.erase(PooledSimulator(udid: golden.udid, name: golden.name, modelName: "iPhone 17"))
        }

        #expect(!harness.simctl.subcommands.contains { $0[0] == "erase" })
    }

    @Test func eraseRefusesACopyWhoseDataIsOutsideTheDeviceSet() throws {
        let harness = try PoolHarness()
        let udid = harness.simctl.add(name: sessionCopyName, dataPath: "/Users/builder/Library/Developer/CoreSimulator/Devices/X")

        let error = #expect(throws: SimulatorPoolError.self) {
            try harness.pool.erase(PooledSimulator(udid: udid, name: sessionCopyName, modelName: "iPhone 17"))
        }

        #expect(error?.description.contains("not inside the device set") == true)
        #expect(!harness.simctl.subcommands.contains { $0[0] == "erase" })
    }

    @Test func eraseRefusesADeviceThatIsNotInTheDeviceSet() throws {
        let harness = try PoolHarness()

        #expect(throws: SimulatorPoolError.self) {
            try harness.pool.erase(PooledSimulator(udid: "UDID-404", name: sessionCopyName, modelName: "iPhone 17"))
        }

        #expect(!harness.simctl.subcommands.contains { $0[0] == "erase" })
    }

    @Test func eraseRefusesADeviceSetOutsideTheAllowedRoot() throws {
        let harness = try PoolHarness(makeSetDirectory: { _ in
            FileManager.default.temporaryDirectory.appending(path: "elsewhere-\(UUID().uuidString)", directoryHint: .isDirectory)
        })
        defer { try? FileManager.default.removeItem(at: harness.setDirectory) }

        #expect(throws: SimulatorPoolError.self) {
            try harness.pool.erase(PooledSimulator(udid: "UDID-1", name: sessionCopyName, modelName: "iPhone 17"))
        }

        #expect(harness.simctl.calls.isEmpty)
    }

    @Test func eraseReportsAFailedErase() throws {
        let harness = try PoolHarness()
        let udid = harness.simctl.add(name: sessionCopyName)
        harness.simctl.failingSubcommands = ["erase"]

        let error = #expect(throws: SimulatorPoolError.self) {
            try harness.pool.erase(PooledSimulator(udid: udid, name: sessionCopyName, modelName: "iPhone 17"))
        }

        #expect(error?.description.contains("simctl erase failed") == true)
    }

    // MARK: Check in

    @Test func checkInShutsDownThenDeletes() throws {
        let harness = try PoolHarness()
        harness.addGoldens()
        let copy = try harness.pool.checkOut(device: nil, slot: .simSlot1, owner: .job(aliveJob))

        harness.pool.checkIn(copy)

        #expect(!harness.names().contains(copyName))
        let tail = harness.simctl.subcommands.suffix(2)
        #expect(Array(tail) == [["shutdown", copy.udid], ["delete", copy.udid]])
    }

    @Test func checkInRefusesAGolden() throws {
        let harness = try PoolHarness()
        harness.addGoldens()
        let golden = try #require(harness.simctl.devices.first)

        harness.pool.checkIn(PooledSimulator(udid: golden.udid, name: golden.name, modelName: "iPhone 17"))

        #expect(harness.simctl.calls.isEmpty)
        #expect(harness.names().contains(golden.name))
        #expect(harness.logLines.contains { $0.contains("Refusing") })
    }

    @Test func checkInContinuesWhenShutdownFailsBecauseDeviceIsShutDown() throws {
        let harness = try PoolHarness()
        harness.addGoldens()
        let copy = try harness.pool.checkOut(device: nil, slot: .simSlot1, owner: .job(aliveJob))
        harness.simctl.failingSubcommands = ["shutdown"]

        harness.pool.checkIn(copy)

        #expect(!harness.names().contains(copyName))
    }

    @Test func checkInLogsAndDoesNotThrowWhenServiceHangs() throws {
        let harness = try PoolHarness()
        harness.simctl.hangingSubcommands = ["list"]
        let copy = PooledSimulator(udid: "UDID-9", name: copyName, modelName: "iPhone 17")

        harness.pool.checkIn(copy)

        #expect(harness.logLines.contains { $0.contains("left for the next sweep") })
    }

    // MARK: Safety

    @Test func refusesDeviceSetOutsideAllowedRootWithoutCallingSimctl() throws {
        let outside = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: outside) }
        let harness = try PoolHarness { _ in outside }

        #expect(throws: SimulatorPoolError.self) {
            try harness.pool.checkOut(device: nil, slot: .simSlot1, owner: .job(aliveJob))
        }
        #expect(throws: SimulatorPoolError.self) { try harness.pool.removeStaleCopies() }
        #expect(throws: SimulatorPoolError.self) { try harness.pool.ensureGoldens() }
        #expect(harness.simctl.calls.isEmpty)
    }

    @Test func refusesSymlinkInsideAllowedRootThatPointsOutside() throws {
        let outside = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: outside) }
        let linkedHarness = try PoolHarness { allowedRoot in
            try FileManager.default.createDirectory(at: allowedRoot, withIntermediateDirectories: true)
            let link = allowedRoot.appending(path: "link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            return link
        }

        do {
            try linkedHarness.pool.removeStaleCopies()
            Issue.record("A set behind an outward symlink was accepted")
        } catch {
            let message = describeForUser(error)
            #expect(message.contains("is not under"))
            #expect(message.contains("docs/mac-run.md"))
        }
        #expect(linkedHarness.simctl.calls.isEmpty)
    }

    @Test func refusesAllowedRootThatIsASymlinkWithoutCallingSimctl() throws {
        let harness = try PoolHarness { allowedRoot in
            let realRoot = allowedRoot.deletingLastPathComponent().appending(path: "real-sims", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: realRoot.appending(path: "Devices"), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: allowedRoot, withDestinationURL: realRoot)
            return allowedRoot.appending(path: "Devices", directoryHint: .isDirectory)
        }

        do {
            _ = try harness.pool.checkOut(device: nil, slot: .simSlot1, owner: .job(aliveJob))
            Issue.record("A symlinked allowed root was accepted")
        } catch {
            let message = describeForUser(error)
            #expect(message.contains("is a symlink to"))
            #expect(message.contains("real-sims"))
        }
        #expect(throws: SimulatorPoolError.self) { try harness.pool.ensureGoldens() }
        #expect(harness.simctl.calls.isEmpty)
    }

    @Test func refusesMissingDeviceSetWithoutCallingSimctl() throws {
        let harness = try PoolHarness()
        try FileManager.default.removeItem(at: harness.setDirectory)

        do {
            try harness.pool.removeStaleCopies()
            Issue.record("A missing set was accepted")
        } catch {
            #expect(describeForUser(error).contains("does not exist"))
        }
        #expect(harness.simctl.calls.isEmpty)
    }

    @Test func acceptsDeviceSetThatIsASymlinkInsideTheAllowedRoot() throws {
        let linkedHarness = try PoolHarness { allowedRoot in
            let realSet = allowedRoot.appending(path: "RealDevices", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: realSet, withIntermediateDirectories: true)
            let link = allowedRoot.appending(path: "Link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realSet)
            return link
        }

        #expect(try linkedHarness.pool.removeStaleCopies().isEmpty)
    }

    // MARK: Failures

    @Test func timedOutSimctlBecomesServiceNotRespondingError() throws {
        let harness = try PoolHarness()
        harness.addGoldens()
        harness.simctl.hangingSubcommands = ["list"]

        do {
            _ = try harness.pool.checkOut(device: nil, slot: .simSlot1, owner: .job(aliveJob))
            Issue.record("checkOut succeeded against a hanging service")
        } catch {
            #expect(
                describeForUser(error)
                    == "The simulator service is not responding: simctl list did not finish within 11 s. "
                    + "builder's CoreSimulatorService may be stuck; it must be restarted before iOS jobs can run.")
        }
    }

    @Test func failedSimctlNamesSubcommandStatusAndStandardError() throws {
        let harness = try PoolHarness()
        harness.addGoldens()
        harness.simctl.failingSubcommands = ["clone"]

        do {
            _ = try harness.pool.checkOut(device: nil, slot: .simSlot1, owner: .job(aliveJob))
            Issue.record("checkOut succeeded although clone failed")
        } catch {
            #expect(describeForUser(error) == "simctl clone failed with exit status 1: scripted failure")
        }
    }

    // MARK: Goldens

    @Test func ensureGoldensCreatesAndWarmsMissingGoldens() throws {
        let harness = try PoolHarness()

        let results = try harness.pool.ensureGoldens()

        #expect(results.map(\.change) == [.created, .created])
        #expect(results.map(\.modelName) == ["iPhone 17", "iPad (A16)"])
        #expect(results.allSatisfy { $0.runtimeIdentifier == newestRuntime })
        #expect(harness.names() == ["mac-node golden iPhone 17", "mac-node golden iPad (A16)"])
        #expect(harness.simctl.devices.allSatisfy { $0.state == "Shutdown" })
        let first = try #require(results.first)
        let warmUp = harness.simctl.subcommands.filter { $0.contains(first.udid) }
        #expect(warmUp == [["bootstatus", first.udid, "-b"], ["shutdown", first.udid]])
    }

    @Test func ensureGoldensLeavesCurrentGoldensUnchanged() throws {
        let harness = try PoolHarness()
        harness.addGoldens()

        let results = try harness.pool.ensureGoldens()

        #expect(results.map(\.change) == [.unchanged, .unchanged])
        #expect(!harness.simctl.subcommands.contains { ["create", "delete", "bootstatus"].contains($0[0]) })
    }

    @Test func ensureGoldensShutsDownABootedCurrentGoldenAndReportsItUnchanged() throws {
        let harness = try PoolHarness()
        let bootedUDID = harness.simctl.add(name: "mac-node golden iPhone 17", state: "Booted")
        harness.simctl.add(name: "mac-node golden iPad (A16)")

        let results = try harness.pool.ensureGoldens()

        #expect(results.map(\.change) == [.unchanged, .unchanged])
        #expect(harness.simctl.devices.allSatisfy { $0.state == "Shutdown" })
        #expect(harness.simctl.subcommands.filter { $0.first == "shutdown" } == [["shutdown", bootedUDID]])
        #expect(harness.logLines.contains { $0.contains("shut it down") })
    }

    @Test func ensureGoldensRefusesToDeleteAnOutdatedGoldenWhoseDataIsOutsideTheDeviceSet() throws {
        let harness = try PoolHarness()
        harness.simctl.add(name: "mac-node golden iPhone 17", runtime: olderRuntime, dataPath: "/somewhere/else/data")
        harness.simctl.add(name: "mac-node golden iPad (A16)")

        do {
            _ = try harness.pool.ensureGoldens()
            Issue.record("An outdated golden outside the device set was deleted")
        } catch {
            #expect(describeForUser(error).contains("outside the device set"))
        }
        #expect(!harness.simctl.subcommands.contains { ["delete", "create"].contains($0[0]) })
        #expect(harness.names().contains("mac-node golden iPhone 17"))
    }

    @Test func ensureGoldensReplacesGoldensOnOlderRuntimes() throws {
        let harness = try PoolHarness()
        harness.simctl.add(name: "mac-node golden iPhone 17", runtime: olderRuntime)
        harness.simctl.add(name: "mac-node golden iPad (A16)")

        let results = try harness.pool.ensureGoldens()

        #expect(results.map(\.change) == [.replaced, .unchanged])
        #expect(harness.simctl.devices.filter { $0.runtimeIdentifier == olderRuntime }.isEmpty)
        #expect(harness.names().filter { $0 == "mac-node golden iPhone 17" }.count == 1)
    }
}
