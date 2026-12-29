import Foundation
import LiveCopyCore

/// `xcrun` replaces itself with `xctest`, so this process is the test's own.
private final class XCTestProcess: HiddenTestProcess {
    private let process = Process()

    var processID: Int32 { process.processIdentifier }

    init(arguments: [String], environment: [String: String], log: URL) throws {
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let output = try FileHandle(forWritingTo: log)
        process.executableURL = URL(filePath: XcodebuildInvocation.xcrunPath)
        process.arguments = ["xctest"] + arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, added in added }
        process.standardOutput = output
        process.standardError = output
        process.standardInput = FileHandle.nullDevice
        try process.run()
    }

    func findExit() -> String? {
        guard !process.isRunning else { return nil }
        let kind = process.terminationReason == .uncaughtSignal ? "signal" : "exit"
        return "\(kind) \(process.terminationStatus)"
    }

    func kill() {
        guard process.isRunning else { return }
        Foundation.kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
    }
}

/// The folders of one job's run in its workspace's stage, on the internal disk.
private struct HiddenUIStage {
    let directory: URL

    func testBundle(_ target: String) -> URL {
        directory.appending(path: "\(target).xctest", directoryHint: .isDirectory)
    }
    var proof: URL { directory.appending(path: "proof", directoryHint: .isDirectory) }

    func slotFolder(_ slot: Resource) -> URL { directory.appending(path: slot.rawValue, directoryHint: .isDirectory) }
    func testFolder(_ test: HiddenTest) -> URL {
        directory.appending(path: "tests/\(HiddenUIStage.fileName(of: test))", directoryHint: .isDirectory)
    }

    static func fileName(of test: HiddenTest) -> String {
        test.identifier.replacingOccurrences(of: "/", with: "-")
    }
}

extension JobExecution {
    private static let harnessLimitMarginSeconds = 60
    /// Listing takes seconds; it holds the build lock, so a hung one must not keep it.
    private static let listingTimeoutSeconds: TimeInterval = 300

    /// Builds the app and the UI tests under the build lock, then runs the tests against hidden copies of the app,
    /// without the desktop.
    func runHiddenUITests(of project: XcodeProject) throws -> JobVerdict {
        let executableDirectory = try ExecutableLocation.currentExecutableDirectory()
        let layerDirectory = executableDirectory.appending(path: "hidden-ui", directoryHint: .isDirectory)
        let harness = executableDirectory.appending(path: LiveCopy.harnessFileName)
        for required in [layerDirectory, harness] where !FileManager.default.fileExists(atPath: required.path) {
            throw CommandLineError.internalFailure("hidden-ui needs \(required.path), which is not installed")
        }

        let xctestrun = try buildForTesting(project)
        let targets = try TestPlanning.testTargets(fromXctestrun: Data(contentsOf: xctestrun)).filter(\.isUITest)
        guard let appPath = targets.first?.appPath, targets.allSatisfy({ $0.appPath == appPath }) else {
            throw CommandLineError.invalidInput("hidden-ui needs UI test targets that test one app")
        }
        let builtApp = try readHiddenUIApp(
            at: xctestrun.deletingLastPathComponent().appending(path: appPath, directoryHint: .isDirectory))
        // For example `Debug`, the folder that this build's products and intermediates are under.
        let configurationFolder = URL(filePath: builtApp.path).deletingLastPathComponent().lastPathComponent

        let buildDirectory = layout.derivedDataDirectory.appending(path: "HiddenUI", directoryHint: .isDirectory)
        let packageDirectory = buildDirectory.appending(path: "package", directoryHint: .isDirectory)
        let scratchDirectory = layout.hiddenUIScratchDirectory
        let built = try buildHiddenUITests(
            targets: targets.map(\.name), configurationFolder: configurationFolder, layer: layerDirectory,
            package: packageDirectory, scratch: scratchDirectory)
        let tests = try HiddenUIPlan.selectTests(
            built.tests, only: request.only, includePerformance: request.includePerformance)

        let stage = HiddenUIStage(
            directory: stageDirectory.appending(path: StageFolders.hiddenUIFolderName, directoryHint: .isDirectory))
        let holder = LockHolder(jobID: id.rawValue, client: request.client, since: now())
        let slots = CopySlots(locks: locks, holder: holder, now: now)
        // Runs last, once the copies are stopped and their folder is removed.
        defer { deleteOldDataOfUITestCopies(in: slots) }
        defer { removeHiddenUIStage() }
        // Runs before the folder is removed: a copy that hung does not end with its pipe.
        defer { desktop.stopProcesses(inside: stage.directory, log: log) }
        try setState(.testing, "Preparing the hidden copies")
        let host = LiveCopyHost(
            tools: tools, executableDirectory: executableDirectory,
            provenDirectory: paths.root.appending(path: "live", directoryHint: .isDirectory))
        let copies = try stageHiddenCopies(of: builtApp, testBundles: built.bundles, in: stage, host: host)
        let proofs = try proveHarness(copies, in: stage, host: host, slots: slots)

        let results = try runHiddenTests(
            tests, copies: copies, slots: slots, harness: harness, stage: stage,
            drawsMenuStandIns: proofs.drawsMenuStandIns)
        var verdict = try makeHiddenUIVerdict(results, selected: tests)
        verdict.summary.warnings = proofs.note.map { [$0] }
        attempt("record the macOS of the proofs") { try host.recordPassedRelease() }
        return verdict
    }

    private func readHiddenUIApp(at app: URL) throws -> SessionApp {
        let plist = BuiltAppLocation.infoPlistURL(ofApp: app, platform: .macos)
        let parsed = try BuiltAppLocation.parseInfoPlist(Data(contentsOf: plist), appPath: app.path)
        guard parsed.bundleID == LiveCopy.supportedBundleID else {
            throw CommandLineError.invalidInput(
                "hidden-ui supports only \(LiveCopy.supportedBundleID), and this scheme tests \(parsed.bundleID); "
                    + "use --kind ui")
        }
        return SessionApp(path: app.path, bundleID: parsed.bundleID, executableName: parsed.executableName)
    }

    // MARK: Building

    private func buildHiddenUITests(
        targets: [String], configurationFolder: String, layer: URL, package: URL, scratch: URL
    ) throws -> (bundles: [String: URL], tests: [HiddenTest]) {
        try holdingBuildLock {
            try setState(.building, "Building the UI tests for hidden copies")
            try writeHiddenUIPackage(
                targets: targets, configurationFolder: configurationFolder, layer: layer, into: package)
            let arguments =
                XcodebuildInvocation.swiftBuildTests(
                    packageDirectory: package, scratchDirectory: scratch, cacheDirectory: paths.swiftPMCacheDirectory)
                // No debug map, which would send a test process from the stage to the build volume. No warnings and no
                // colours: the client's tests against the layer give megabytes of them in the job's log.
                + ["-Xswiftc", "-gnone", "-Xswiftc", "-suppress-warnings", "-Xswiftc", "-no-color-diagnostics"]
            guard try runCompile(XcodebuildInvocation.xcrunPath, arguments, in: package) == 0 else {
                throw JobVerdict(
                    outcome: .buildFailed,
                    message: "The UI tests did not compile for hidden copies: they use something the test layer does "
                        + "not declare, so run them with kind ui")
            }
            let locations = [
                "--package-path", package.path, "--scratch-path", scratch.path,
                "--cache-path", paths.swiftPMCacheDirectory.path,
            ]
            let listing = try listHiddenUITests(locations: locations, package: package, scratch: scratch)
            let binPath = try captureOutput(
                XcodebuildInvocation.xcrunPath, ["swift", "build", "--show-bin-path"] + locations, in: package)
            let bin = URL(filePath: String(decoding: binPath, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            // SwiftPM builds one bundle for each test target.
            let bundles = targets.map { ($0, bin.appending(path: "\($0).xctest", directoryHint: .isDirectory)) }
            return (
                Dictionary(uniqueKeysWithValues: bundles),
                HiddenUIPlan.listedTests(in: String(decoding: listing, as: UTF8.self), targets: targets))
        }
    }

    /// The output of `swift test list`. Listing loads the test bundles, so it runs under the memory limit, which ends
    /// the job, and what it leaves running is stopped.
    private func listHiddenUITests(locations: [String], package: URL, scratch: URL) throws -> Data {
        let listingFile = resultsDirectory.appending(path: "enumeration.log")
        defer { stopLeftoverScratchTests() }
        let exitStatus: Int32
        do {
            exitStatus = try runLogged(
                XcodebuildInvocation.xcrunPath, ["swift", "test", "list", "--skip-build"] + locations, in: package,
                timeoutSeconds: Self.listingTimeoutSeconds,
                memoryGuard: makeTestMemoryGuard(watching: [scratch]), outputFile: listingFile)
        } catch ProcessRunnerError.timedOut {
            let minutes = Int(Self.listingTimeoutSeconds / 60)
            throw CommandLineError.internalFailure("swift test list was stopped after \(minutes) minutes")
        }
        guard exitStatus == 0 else {
            throw CommandLineError.internalFailure("swift test list failed; see \(listingFile.path)")
        }
        return try Data(contentsOf: listingFile)
    }

    /// The layer's sources and, unchanged, the sources Xcode compiled into each UI test target.
    private func writeHiddenUIPackage(
        targets: [String], configurationFolder: String, layer: URL, into package: URL
    ) throws {
        var files = ["Package.swift": Data(try HiddenUIPlan.packageManifest(testTargets: targets).utf8)]
        for module in HiddenUIPlan.layerModules {
            for source in try swiftSources(in: layer.appending(path: module)) {
                files["Sources/\(module)/\(source.lastPathComponent)"] = try Data(contentsOf: source)
            }
        }
        let layerTestSources = try swiftSources(in: layer.appending(path: HiddenUIPlan.layerTestFolder))
        for target in targets {
            for source in layerTestSources {
                files["Tests/\(target)/HiddenUILayer-\(source.lastPathComponent)"] = try Data(contentsOf: source)
            }
            for source in try compiledSources(of: target, configurationFolder: configurationFolder) {
                let text = try String(contentsOf: source, encoding: .utf8)
                files["Tests/\(target)/\(source.lastPathComponent)"] = Data(
                    HiddenUIPlan.keepingLocation(of: text, at: source.path).utf8)
            }
        }
        try GeneratedFolder.write(files, into: package, under: paths.root)
    }

    private func swiftSources(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }

    /// The source files of the UI test target that are the client's own, not ones the build generated.
    private func compiledSources(of target: String, configurationFolder: String) throws -> [URL] {
        let fileList = try HiddenUIPlan.findSwiftFileList(
            of: target, configurationFolder: configurationFolder,
            intermediates: layout.derivedDataDirectory.appending(path: "Build/Intermediates.noindex"))
        guard let fileList else {
            throw CommandLineError.internalFailure("The build left no list of the sources of \(target)")
        }
        let sourcePrefix = layout.sourceDirectory.resolvingSymlinksInPath().path + "/"
        let sources = HiddenUIPlan.sourceFiles(fromFileList: try String(contentsOf: fileList, encoding: .utf8))
            .map { URL(filePath: $0).resolvingSymlinksInPath() }
            .filter { $0.path.hasPrefix(sourcePrefix) }
        guard !sources.isEmpty else {
            throw CommandLineError.internalFailure("The UI test target \(target) has no sources in the workspace")
        }
        return sources
    }

    // MARK: Staging

    /// Copies the test bundles, and the app once for each slot, to the internal disk, each app under the slot's own
    /// bundle id.
    private func stageHiddenCopies(
        of builtApp: SessionApp, testBundles: [String: URL], in stage: HiddenUIStage, host: any LiveCopyHosting
    ) throws -> [Resource: SessionApp] {
        removeHiddenUIStage()
        try FileManager.default.createDirectory(at: stage.directory, withIntermediateDirectories: true)
        let builtRoot = try ConfinedDeletion.macTestRoot(paths.root)
        let rootPrefixLength = paths.root.resolvingSymlinksInPath().path.count + 1
        let sizeInRoot = { (url: URL) in
            try builtRoot.allocatedSize(of: String(url.resolvingSymlinksInPath().path.dropFirst(rootPrefixLength)))
        }
        let appBytes = try sizeInRoot(URL(filePath: builtApp.path))
        let bundleBytes = try testBundles.values.reduce(0) { try $0 + sizeInRoot($1) }
        let stageDeletion = try ConfinedDeletion(root: paths.stageRoot)
        // The copies are new each time, and what else the workspace has staged stays.
        try makeRoomForStage(
            productBytes: appBytes * CopyUse.uiTest.slots.count + bundleBytes, currentStageBytes: 0,
            keptStageBytes: try stageDeletion.allocatedSize(of: workspaceID.rawValue), using: stageDeletion)
        try Data().write(to: stageDirectory.appending(path: lastUsedFileName))

        for (target, bundle) in testBundles {
            try copyIntoStage(bundle, to: stage.testBundle(target))
        }
        var copies: [Resource: SessionApp] = [:]
        for slot in CopyUse.uiTest.slots {
            try throwIfInterrupted()
            var copy = builtApp
            copy.path = stage.slotFolder(slot).appending(path: URL(filePath: builtApp.path).lastPathComponent).path
            try copyIntoStage(URL(filePath: builtApp.path), to: URL(filePath: copy.path))
            copies[slot] = try host.prepare(copy, bundleID: LiveCopy.bundleID(of: builtApp.bundleID, for: .uiTest, in: slot))
        }
        return copies
    }

    private func copyIntoStage(_ source: URL, to destination: URL) throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try captureOutput(homebrewRsyncPath, ["-a", source.path + "/", destination.path + "/"])
    }

    private func removeHiddenUIStage() {
        let folder = stageDirectory.appending(path: StageFolders.hiddenUIFolderName)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        attempt("remove the hidden copies from the stage") {
            let stageDeletion = try ConfinedDeletion(root: paths.stageRoot)
            _ = try stageDeletion.moveToTrash("\(workspaceID.rawValue)/\(StageFolders.hiddenUIFolderName)")
            try stageDeletion.emptyTrash()
        }
    }

    /// The copies' containers are used again by every job, so what tests left there is aged out. A cancelled job
    /// leaves that to the next one: its runner is killed soon after.
    private func deleteOldDataOfUITestCopies(in slots: CopySlots) {
        attempt("delete old test data of the hidden copies") {
            try setState(.testing, "Deleting old test data of the hidden copies")
            try TestFileFolders(paths: paths, now: now).deleteOldEntriesOfUITestCopies(
                in: slots, isInterrupted: { (try? throwIfInterrupted()) == nil }, log: log)
        }
    }

    /// No proof, no test: once per job, on whichever slot is free first.
    private func proveHarness(
        _ copies: [Resource: SessionApp], in stage: HiddenUIStage, host: any LiveCopyHosting, slots: CopySlots
    ) throws -> ProofOutcome {
        let waitStarted = now()
        var taken = try slots.take(isRunningNone: true)
        while taken == nil {
            try throwIfInterrupted()
            guard now().timeIntervalSince(waitStarted) < TimeInterval(request.lockWaitSeconds) else {
                throw slots.makeTimeOutError()
            }
            Thread.sleep(forTimeInterval: lockPollInterval)
            taken = try slots.take(isRunningNone: true)
        }
        guard let taken, let app = copies[taken.resource] else {
            throw CommandLineError.internalFailure("No hidden copy for the slot that the proofs took")
        }
        defer { taken.lock.release() }
        let files = SessionFiles(directory: stage.proof, internalDirectory: stage.proof)
        try FileManager.default.createDirectory(at: stage.proof, withIntermediateDirectories: true)
        return try host.prove(app, files: files, fixture: nil, log: log)
    }

    // MARK: Running

    private func runHiddenTests(
        _ tests: [HiddenTest], copies: [Resource: SessionApp], slots: CopySlots, harness: URL, stage: HiddenUIStage,
        drawsMenuStandIns: Bool
    ) throws -> [HiddenTestResult] {
        let limitSeconds = request.testTimeoutSeconds ?? XcodebuildInvocation.defaultTestTimeoutSeconds
        let logs = resultsDirectory.appending(path: "tests", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try setState(.testing, "Running \(tests.count) UI tests in hidden copies")

        // Every copy runs from the stage, and every test process names its bundle there.
        let memoryGuard = makeTestMemoryGuard(watching: [stage.directory])
        memoryGuard.start()
        defer { _ = memoryGuard.stop() }
        var startedBySlot: [Resource: StartedHiddenTest] = [:]
        var finishedResults: [HiddenTestResult] = []
        let throwIfOverMemoryLimit = {
            guard let breach = memoryGuard.findBreach() else { return }
            breach.stopLines.forEach(self.log)
            let test = HiddenUIPlan.findTest(of: breach.process, among: Array(startedBySlot.values))
            throw JobVerdict(
                outcome: .testsFailed, message: breach.message(runningTest: test?.identifier),
                summary: try self.summarizeHiddenResults(finishedResults, selected: finishedResults.map(\.test)))
        }

        let scheduler = HiddenUIScheduler(
            slots: slots, timeLimitSeconds: TimeInterval(limitSeconds),
            slotWaitSeconds: TimeInterval(request.lockWaitSeconds), now: now,
            sleep: { Thread.sleep(forTimeInterval: $0) },
            throwIfInterrupted: {
                try self.throwIfInterrupted()
                try throwIfOverMemoryLimit()
            },
            start: { test, slot in
                let folder = stage.testFolder(test)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                guard let app = copies[slot] else { preconditionFailure("No copy for \(slot.rawValue)") }
                self.log("Starting \(test.identifier) on \(slot.rawValue)")
                let process = try XCTestProcess(
                    arguments: ["-XCTest", test.selector, stage.testBundle(test.target).path],
                    environment: [
                        HiddenTestEnvironment.app: app.path, HiddenTestEnvironment.harness: harness.path,
                        HiddenTestEnvironment.folder: folder.path,
                        HiddenTestEnvironment.limitSeconds: String(limitSeconds + Self.harnessLimitMarginSeconds),
                        HiddenTestEnvironment.runnerProcessID: String(getpid()),
                    ].merging(drawsMenuStandIns ? [HiddenTestEnvironment.menuStandIns: "1"] : [:]) { $1 },
                    log: logs.appending(path: "\(HiddenUIStage.fileName(of: test)).log"))
                startedBySlot[slot] = StartedHiddenTest(
                    test: test, processID: process.processID, copyFolder: stage.slotFolder(slot))
                return process
            },
            collect: { test, slot, exit in
                self.desktop.stopProcesses(inside: stage.slotFolder(slot), log: self.log)
                return self.collectHiddenResult(of: test, in: stage.testFolder(test), exit: exit, limitSeconds: limitSeconds)
            },
            stopCopies: { self.desktop.stopProcesses(inside: stage.directory, log: self.log) },
            onProgress: { results, runningCount in
                finishedResults = results
                try self.setState(.testing, "\(results.count) of \(tests.count) tests done, \(runningCount) running")
            })
        let results = try scheduler.run(tests)
        // The process over the limit may have been the last test's.
        try throwIfOverMemoryLimit()
        return results
    }

    private func collectHiddenResult(of test: HiddenTest, in folder: URL, exit: String?, limitSeconds: Int) -> HiddenTestResult {
        let written = try? JSONDecoder().decode(
            HiddenTestReport.self, from: Data(contentsOf: folder.appending(path: HiddenTestReport.fileName)))
        var report = HiddenUIPlan.judge(written, exit: exit, limitSeconds: limitSeconds)
        // The copy's own guard says so in its log, also when the test's process left no report.
        let harnessLogs = readHarnessLogs(in: folder)
        if harnessLogs.contains(where: HiddenUIPlan.showsVisibleCopy) { report.wasCopyVisible = true }
        report = HiddenUIPlan.failingForCrash(report, harnessLogs: harnessLogs)
        keepCrashedCopyLogs(harnessLogs.filter(HiddenUIPlan.showsCrash), of: test)
        let picture = folder.appending(path: HiddenTestReport.pictureFileName)
        log("\(test.identifier): \(report.outcome.rawValue)")
        return HiddenTestResult(
            test: test, report: report, pictureFile: FileManager.default.fileExists(atPath: picture.path) ? picture : nil)
    }

    /// The stage goes with the job, so the whole log of a crashed copy is kept in the results folder.
    private func keepCrashedCopyLogs(_ harnessLogs: [String], of test: HiddenTest) {
        for (index, harnessLog) in harnessLogs.enumerated() {
            let name = "crash-logs/\(HiddenUIStage.fileName(of: test))-\(index + 1).log"
            attempt("keep the log of a crashed copy of \(test.identifier)") {
                let file = resultsDirectory.appending(path: name)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                // It holds the app's text, so only this user may read it.
                guard FileManager.default.createFile(
                    atPath: file.path, contents: Data(harnessLog.utf8), attributes: [.posixPermissions: 0o600])
                else { throw CommandLineError.internalFailure("Cannot create \(file.path)") }
                log("\(test.identifier): a copy crashed, its log is in \(name)")
            }
        }
    }

    /// The harness logs of the copies that the test of `folder` launched, each in a folder of its own.
    private func readHarnessLogs(in folder: URL) -> [String] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return entries.filter { $0.lastPathComponent.hasPrefix("copy-") }
            .compactMap { try? String(decoding: Data(contentsOf: $0.appending(path: "harness.log")), as: UTF8.self) }
    }

    // MARK: Outcome

    private func makeHiddenUIVerdict(_ results: [HiddenTestResult], selected: [HiddenTest]) throws -> JobVerdict {
        let summary = try summarizeHiddenResults(results, selected: selected)
        guard let counts = summary.counts else { preconditionFailure("A summary of tests has counts") }
        let outcome: JobOutcome = counts.failed > 0 ? .testsFailed : .passed
        let headline = counts.failed > 0 ? "Tests failed" : "Tests passed"
        return JobVerdict(outcome: outcome, message: "\(headline): \(HiddenUIPlan.describe(counts))", summary: summary)
    }

    /// The summary of `results`, with the pictures of the failed tests kept in the results folder.
    private func summarizeHiddenResults(_ results: [HiddenTestResult], selected: [HiddenTest]) throws -> ResultSummary {
        let attachments = resultsDirectory.appending(path: "attachments", directoryHint: .isDirectory)
        var screenshots: [String] = []
        for result in results where result.report.outcome == .failed {
            guard let picture = result.pictureFile else { continue }
            attempt("keep the picture of \(result.test.identifier)") {
                try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
                let name = "\(HiddenUIStage.fileName(of: result.test)).png"
                try FileManager.default.copyItem(at: picture, to: attachments.appending(path: name))
                screenshots.append("attachments/\(name)")
            }
        }
        var summary = try HiddenUIPlan.summarize(results, selected: selected, screenshots: screenshots)
        summary.failurePreviews = makeFailurePreviews(for: screenshots)
        return summary
    }
}
