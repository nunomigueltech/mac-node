import Foundation

struct XcodeProject {
    let directory: URL
    let context: XcodebuildContext
}

/// What one `xcodebuild test-without-building` run left in its result bundle. `failures` and `caseResults`
/// are nil when the tests tree could not be read.
struct TestRunResult: Equatable {
    var exitStatus: Int32
    var counts: TestCounts?
    var failures: [TestFailure]?
    var caseResults: [String: TestCaseResult]?
    var attachments: [FailureAttachment]
}

private struct TestDestination {
    let argument: String
    /// The pool copy the tests run on; nil on macOS.
    var simulatorCopy: PooledSimulator?
}

private let xunitFileNames = ["xunit.xml", "xunit-swift-testing.xml"]
private let xctestrunClockSkewAllowanceSeconds: TimeInterval = 2
private let packageTestTimeoutSeconds: TimeInterval = 600

// MARK: - Clean

extension JobExecution {
    /// Runs with the workspace lock held, so nothing else builds into the folder. Only moves the folder into the
    /// trash: `gc` empties the trash, and emptying it here would race another job or a gc run. A failed move ends
    /// the job, because building on the old products is what `clean` is there to prevent.
    func moveDerivedDataToTrash() throws {
        let relativePath = String(layout.derivedDataDirectory.path.dropFirst(paths.root.path.count + 1))
        do {
            let deletion = try ConfinedDeletion.macTestRoot(paths.root)
            switch try deletion.moveToTrash(relativePath) {
            case .alreadyGone:
                log("Clean: nothing to move, \(relativePath) does not exist")
            case .moved:
                log("Clean: moved \(relativePath) to the trash; gc frees the space")
            }
        } catch {
            throw JobVerdict(
                outcome: .error, message: "Cannot move \(relativePath) to the trash for clean: \(describeForUser(error))")
        }
    }
}

// MARK: - Project resolution

extension JobExecution {
    func resolveProjectDirectory() throws -> URL {
        guard let subdirectory = request.subdir else { return layout.sourceDirectory }
        return try SourcePathResolution.resolve(subdirectory, within: layout.sourceDirectory, option: "--subdir")
    }

    func resolveXcodeProject(in directory: URL) throws -> XcodeProject {
        let container = try resolveContainer(in: directory)
        let scheme = try resolveScheme(of: container, in: directory)
        log("Using \(container.url.path(percentEncoded: false)), scheme \(scheme)")
        let context = XcodebuildContext(
            container: container,
            scheme: scheme,
            platform: request.platform,
            derivedDataDirectory: layout.derivedDataDirectory,
            packagesDirectory: paths.xcodePackagesDirectory
        )
        return XcodeProject(directory: directory, context: context)
    }

    private func resolveContainer(in directory: URL) throws -> XcodeContainer {
        let sourceDirectory = layout.sourceDirectory
        if let workspaceFile = request.workspaceFile {
            let url = try SourcePathResolution.resolve(workspaceFile, within: sourceDirectory, option: "--workspace-file")
            return .workspace(withoutTrailingSlash(url))
        }
        if let project = request.project {
            let url = try SourcePathResolution.resolve(project, within: sourceDirectory, option: "--project")
            return .project(withoutTrailingSlash(url))
        }
        return try ProjectDetection.findXcodeContainer(in: directory)
    }

    /// xcodebuild arguments should not end in a slash, which directory URLs do.
    private func withoutTrailingSlash(_ url: URL) -> URL {
        URL(filePath: url.path(percentEncoded: false), directoryHint: .notDirectory)
    }

    private func resolveScheme(of container: XcodeContainer, in directory: URL) throws -> String {
        if let scheme = request.scheme { return scheme }
        let listArguments = ProjectDetection.listArguments(
            container: container, packagesDirectory: paths.xcodePackagesDirectory)
        let listing = try captureOutput(XcodebuildInvocation.xcodebuildPath, listArguments, in: directory)
        return try ProjectDetection.chooseScheme(listOutput: listing, container: container, requested: nil)
    }
}

// MARK: - Build

extension JobExecution {
    /// Runs `body` while holding the build lock, with the build temp folder, which is emptied before the lock is
    /// released.
    private func holdingBuildLock<Result>(_ body: () throws -> Result) throws -> Result {
        let buildLock = try acquireLock([locks.lock(for: .build)])
        defer { buildLock.release() }
        claimTemporaryFolder(.build)
        defer { releaseTemporaryFolder() }
        return try body()
    }

    func runBuild(of project: XcodeProject) throws -> JobVerdict {
        return try holdingBuildLock {
            try setState(.building, "Building \(project.context.scheme)")

            let resultBundle = resultsDirectory.appending(path: "build.xcresult")
            try buildOrThrowFailure(XcodebuildInvocation.build(project.context, resultBundle: resultBundle), project, resultBundle)
            return JobVerdict(outcome: .passed, message: "Build succeeded")
        }
    }

    private func buildOrThrowFailure(_ arguments: [String], _ project: XcodeProject, _ resultBundle: URL) throws {
        let exitStatus = try runLogged(XcodebuildInvocation.xcodebuildPath, arguments, in: project.directory)
        guard exitStatus != 0 else { return }
        throw makeBuildFailure(resultBundle: resultBundle)
    }

    private func makeBuildFailure(resultBundle: URL) -> JobVerdict {
        let buildErrors =
            attempt("read build errors") {
                try ResultParsing.buildErrors(
                    fromBuildResults: captureOutput(
                        XcresultTool.xcrunPath, XcresultTool.buildResultsArguments(bundle: resultBundle)))
            } ?? []
        let message = buildErrors.isEmpty ? "Build failed" : "Build failed: \(buildErrors.count) error(s)"
        return JobVerdict(outcome: .buildFailed, message: message, summary: ResultSummary(buildErrors: buildErrors))
    }
}

// MARK: - Package tests

extension JobExecution {
    /// Compiles under the build lock and runs the tests under a package slot, so that other jobs can build
    /// meanwhile.
    func runPackageTests(in packageDirectory: URL) throws -> JobVerdict {
        try ProjectDetection.requirePackageManifest(in: packageDirectory)
        let scratchDirectory = layout.derivedDataDirectory.appending(path: "SwiftPM", directoryHint: .isDirectory)
        stopLeftoverPackageTests(in: scratchDirectory)
        try buildPackageTests(in: packageDirectory, scratchDirectory: scratchDirectory)
        return try holdingPackageSlot {
            defer { stopLeftoverPackageTests(in: scratchDirectory) }
            return try runBuiltPackageTests(in: packageDirectory, scratchDirectory: scratchDirectory)
        }
    }

    /// `swift test` leaves its test processes running when it is killed. The job holds the workspace lock, so
    /// whatever runs from its scratch folder is left over.
    private func stopLeftoverPackageTests(in scratchDirectory: URL) {
        desktop.stopProcesses(launchedWith: scratchDirectory, log: log)
    }

    private func buildPackageTests(in packageDirectory: URL, scratchDirectory: URL) throws {
        try holdingBuildLock {
            try setState(.building, "Building package tests")

            let arguments = XcodebuildInvocation.swiftBuildTests(
                packageDirectory: packageDirectory, scratchDirectory: scratchDirectory,
                cacheDirectory: paths.swiftPMCacheDirectory)
            guard try runLogged(XcodebuildInvocation.xcrunPath, arguments, in: packageDirectory) == 0 else {
                throw JobVerdict(outcome: .buildFailed, message: "The package did not build")
            }
        }
    }

    private func holdingPackageSlot<Result>(_ body: () throws -> Result) throws -> Result {
        let slot = try acquireLock(Resource.packageSlots.map { locks.lock(for: $0) })
        defer { slot.release() }
        return try body()
    }

    private func runBuiltPackageTests(in packageDirectory: URL, scratchDirectory: URL) throws -> JobVerdict {
        try setState(.testing, "Running package tests")

        let arguments = XcodebuildInvocation.swiftTest(
            packageDirectory: packageDirectory,
            scratchDirectory: scratchDirectory,
            cacheDirectory: paths.swiftPMCacheDirectory,
            xunitOutput: resultsDirectory.appending(path: "xunit.xml"),
            includePerformance: request.includePerformance
        )
        let exitStatus: Int32
        do {
            exitStatus = try runLogged(
                XcodebuildInvocation.xcrunPath, arguments, in: packageDirectory,
                timeoutSeconds: packageTestTimeoutSeconds)
        } catch ProcessRunnerError.timedOut {
            let minutes = Int(packageTestTimeoutSeconds / 60)
            return JobVerdict(outcome: .testsFailed, message: "Package tests were stopped after \(minutes) minutes")
        }

        let documents = try xunitFileNames
            .map { resultsDirectory.appending(path: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
            .map { try Data(contentsOf: $0) }
        guard !documents.isEmpty else {
            return JobVerdict(outcome: .error, message: "swift test produced no results")
        }
        let xunit = try ResultParsing.xunitSummary(from: documents)
        let summary = ResultSummary(counts: xunit.counts, failures: xunit.failures)
        return makeTestVerdict(exitStatus: exitStatus, summary: summary)
    }
}

// MARK: - Xcode tests

extension JobExecution {
    func runXcodeTests(of project: XcodeProject, kind: TestKind) throws -> JobVerdict {
        let builtXctestrun = try buildForTesting(project)
        let targets = try TestPlanning.testTargets(fromXctestrun: Data(contentsOf: builtXctestrun))
        let onlyTesting = try TestPlanning.onlyTesting(kind: kind, targets: targets, only: request.only)
        let xctestrun = isMacUITestRun(kind) ? try stageTestProducts(forXctestrun: builtXctestrun) : builtXctestrun

        let testLock = try acquireLock(testResourceLocks())
        defer { testLock.release() }
        // What simulator apps and runners write is in their simulator copy, which is deleted after the run.
        if request.platform == .macos { claimTemporaryFolder(.desktop) }
        defer { releaseTemporaryFolder() }
        // Runs after the processes left in the stage are stopped, below, and before the desktop is released.
        defer { if isMacUITestRun(kind) { TestFileFolders(paths: paths, now: now).deleteOldEntries(log: log) } }
        try setState(.testing, "Running \(kind.rawValue) tests")
        // XCUITest starts the app through LaunchServices, so it outlives xcodebuild, a failed run and a cancel.
        defer { if isMacUITestRun(kind) { desktop.stopProcesses(inside: stageDirectory, log: log) } }
        var windowCountsBeforeTests: [String: Int] = [:]
        if isMacUITestRun(kind) { windowCountsBeforeTests = try prepareDesktopForUITests(stoppingInside: paths.stageRoot) }

        // A macOS UI test run must not touch the build volume from the runner, which would raise a privacy prompt.
        // The next staging deletes this folder, since it is not a product of the build.
        let derivedDataDirectory =
            isMacUITestRun(kind)
            ? stageDirectory.appending(path: "DerivedData", directoryHint: .isDirectory) : layout.derivedDataDirectory
        let destination = try chooseDestination(holding: testLock)
        defer { destination.simulatorCopy.map(simulatorPool.checkIn) }
        let enumeratedTests = enumerateTests(
            in: xctestrun, destination: destination, derivedDataDirectory: derivedDataDirectory)
        let skipTesting = findPerformanceTests(among: enumeratedTests)
        let expectedTestCount = enumeratedTests.map {
            TestPlanning.expectedTestCount(among: $0, onlyTesting: onlyTesting, skipTesting: skipTesting)
        }

        func runTests(_ pass: TestPass, _ onlyTesting: [String], _ skipTesting: [String]) throws -> TestRunResult {
            let resultBundle = resultsDirectory.appending(path: pass.resultBundleName)
            let arguments = XcodebuildInvocation.testWithoutBuilding(
                xctestrun: xctestrun,
                destination: destination.argument,
                derivedDataDirectory: derivedDataDirectory,
                resultBundle: resultBundle,
                onlyTesting: onlyTesting,
                skipTesting: skipTesting,
                isSerial: TestPlanning.runsSerially(kind, platform: request.platform),
                testTimeoutSeconds: kind.includesUITests
                    ? request.testTimeoutSeconds ?? XcodebuildInvocation.defaultTestTimeoutSeconds : nil
            )
            let exitStatus = try runLogged(XcodebuildInvocation.xcodebuildPath, arguments, in: project.directory)
            return readTestRun(exitStatus: exitStatus, resultBundle: resultBundle, attachmentsName: pass.attachmentsDirectoryName)
        }

        let firstRun = try runTests(.first, onlyTesting, skipTesting)
        var finalRun = firstRun
        var warnings: [String] = []
        if isMacUITestRun(kind) {
            do {
                let retry = try retryScreenLookupFailures(of: firstRun, expectedTestCount: expectedTestCount) { try runTests(.screenLookupRetry, $0, []) }
                finalRun = retry.run
                warnings += retry.warnings
            } catch let interruption as JobInterruption {
                // The first run's results are still the job's results.
                let verdict = makeVerdict(for: interruption)
                throw JobVerdict(outcome: verdict.outcome, message: verdict.message, summary: makeSummary(of: firstRun))
            }
            warnings += reportDisplayIDs(seenInFailuresOf: (firstRun.failures ?? []) + (finalRun.failures ?? []))
            warnings += warnAboutWindowsLeftOpen(since: windowCountsBeforeTests) ?? []
        }
        var summary = makeSummary(of: finalRun)
        summary.warnings = warnings.isEmpty ? nil : warnings
        return makeTestVerdict(exitStatus: finalRun.exitStatus, summary: summary)
    }

    private enum TestPass {
        case first, screenLookupRetry

        var resultBundleName: String { self == .first ? "test.xcresult" : "test-retry.xcresult" }
        var attachmentsDirectoryName: String { self == .first ? "attachments" : "attachments-retry" }
    }

    /// Stops what a run left in the stage, refuses to start under a system dialog and hides the other apps.
    /// Returns the window counts read before the apps were hidden.
    private func prepareDesktopForUITests(stoppingInside stageRoot: URL) throws -> [String: Int] {
        desktop.stopLeftoversInStage(
            root: stageRoot, keeping: SessionStore(paths: paths).listRunningLiveSessionDirectories(), log: log)
        try desktop.requireNoSystemDialog()
        let windowCounts = desktop.readWindowCounts()
        desktop.hideOtherApps(except: nil, log: log)
        return windowCounts
    }

    // MARK: Screen lookup retry

    /// Runs the tests that failed only because the display changed once more, in a new xcodebuild run, with the
    /// test lock still held. Returns the first run when nothing qualifies or the re-run cannot stand for the
    /// tests; only an interruption is thrown.
    private func retryScreenLookupFailures(
        of firstRun: TestRunResult, expectedTestCount: Int?, rerun: ([String]) throws -> TestRunResult
    ) throws -> (run: TestRunResult, warnings: [String]) {
        try throwIfInterrupted()
        let testsToRetry = ScreenLookupRetry.testsToRetry(in: firstRun.failures ?? [])
        guard !testsToRetry.isEmpty else { return (firstRun, []) }
        let bundles = ScreenLookupRetry.BundleNames(
            firstRun: TestPass.first.resultBundleName, retry: TestPass.screenLookupRetry.resultBundleName)

        do {
            _ = try prepareDesktopForUITests(stoppingInside: paths.stageRoot)
        } catch {
            log("Not re-running: \(describeForUser(error))")
            return (firstRun, [])
        }

        let firstRunStands = {
            (firstRun, [ScreenLookupRetry.unreadWarning(retriedTests: testsToRetry, bundles: bundles)])
        }
        let retryRun: TestRunResult
        do {
            retryRun = try rerun(testsToRetry)
        } catch let interruption as JobInterruption {
            throw interruption
        } catch {
            log("The re-run failed: \(describeForUser(error))")
            log(ScreenLookupRetry.unreadLogLine(retriedCount: testsToRetry.count))
            return firstRunStands()
        }
        guard let combinedRun = ScreenLookupRetry.combine(
            first: firstRun, retry: retryRun, retriedTests: testsToRetry, expectedTestCount: expectedTestCount),
            let retryResults = retryRun.caseResults
        else {
            log(ScreenLookupRetry.unreadLogLine(retriedCount: testsToRetry.count))
            return firstRunStands()
        }
        let screenIDs = ScreenLookupRetry.screenIDs(in: firstRun.failures ?? [])
        log(ScreenLookupRetry.logLine(retriedCount: testsToRetry.count, screenIDs: screenIDs))
        let warning = ScreenLookupRetry.warning(
            retriedTests: testsToRetry, retryResults: retryResults, screenIDs: screenIDs, bundles: bundles)
        return (combinedRun, [warning])
    }

    /// Logs the display IDs the run saw when there is more than one, and returns that as a warning.
    private func reportDisplayIDs(seenInFailuresOf failures: [TestFailure]) -> [String] {
        let displayIDsInLog = attempt("read the job log") {
            ScreenLookupRetry.displayIDs(inLog: try store.readLog(id, fromOffset: 0, maxBytes: Int.max).text)
        }
        let displayIDs = Set((displayIDsInLog ?? []) + ScreenLookupRetry.screenIDs(in: failures)).sorted()
        guard displayIDs.count > 1 else { return [] }
        let line = ScreenLookupRetry.displayIDsLine(displayIDs)
        log(line)
        return [line]
    }

    /// Stops the app under test first, so its own windows are not counted, then logs and returns a warning for
    /// every app that has more windows than before the tests (a Finder window a drag test never closed).
    private func warnAboutWindowsLeftOpen(since countsBefore: [String: Int]) -> [String]? {
        desktop.stopProcesses(inside: stageDirectory, log: log)
        guard let warning = desktop.describeWindowsLeftOpen(since: countsBefore) else { return nil }
        log(warning)
        return [warning]
    }

    /// Builds under the build lock, which is released before the test resource is taken.
    private func buildForTesting(_ project: XcodeProject) throws -> URL {
        return try holdingBuildLock {
            try setState(.building, "Building \(project.context.scheme) for testing")

            let startedAt = now()
            let resultBundle = resultsDirectory.appending(path: "build.xcresult")
            let arguments = XcodebuildInvocation.buildForTesting(project.context, resultBundle: resultBundle)
            try buildOrThrowFailure(arguments, project, resultBundle)

            return try TestPlanning.findXctestrun(
                in: layout.derivedDataDirectory.appending(path: "Build/Products", directoryHint: .isDirectory),
                platform: request.platform,
                modifiedSince: startedAt.addingTimeInterval(-xctestrunClockSkewAllowanceSeconds)
            )
        }
    }

    private func testResourceLocks() -> [NamedLock] {
        switch request.platform {
        case .macos: [locks.lock(for: .macDesktop)]
        case .iosSimulator: Resource.simSlots.map { locks.lock(for: $0) }
        }
    }

    private func chooseDestination(holding testLock: HeldLock) throws -> TestDestination {
        switch request.platform {
        case .macos:
            let argument = XcodebuildInvocation.destination(for: .macos, simulatorUDID: nil)
            return TestDestination(argument: argument)
        case .iosSimulator:
            guard let slot = Resource.simSlots.first(where: { locks.lock(for: $0) == testLock.lock }) else {
                preconditionFailure("\(testLock.lock.name) is not a simulator slot")
            }
            let copy: PooledSimulator
            do {
                copy = try simulatorPool.checkOut(device: request.device, slot: slot, owner: .job(id))
            } catch {
                // A cancel or SIGTERM may have killed simctl; that is a cancellation, not a simulator failure.
                try throwIfInterrupted()
                throw error
            }
            log("Using simulator \(copy.name) (\(copy.udid)), a copy of \(copy.modelName)")
            let argument = XcodebuildInvocation.destination(for: .iosSimulator, simulatorUDID: copy.udid)
            return TestDestination(argument: argument, simulatorCopy: copy)
        }
    }

    /// The tests the xctestrun lists, or nil when the enumeration fails.
    private func enumerateTests(
        in xctestrun: URL, destination: TestDestination, derivedDataDirectory: URL
    ) -> [String]? {
        let enumerationFile = resultsDirectory.appending(path: "tests.json")
        return attempt("enumerate tests") {
            _ = try captureOutput(
                XcodebuildInvocation.xcodebuildPath,
                XcodebuildInvocation.enumerateTests(
                    xctestrun: xctestrun, destination: destination.argument,
                    derivedDataDirectory: derivedDataDirectory, outputFile: enumerationFile))
            return try TestPlanning.testIdentifiers(fromEnumeration: Data(contentsOf: enumerationFile))
        }
    }

    /// Performance tests are skipped unless requested. A failed enumeration skips nothing.
    private func findPerformanceTests(among enumeratedTests: [String]?) -> [String] {
        guard !request.includePerformance else { return [] }
        let performanceTests = TestPlanning.performanceTests(in: enumeratedTests ?? [])
        log("Skipping \(performanceTests.count) performance test(s)")
        return performanceTests
    }

    private func readTestRun(exitStatus: Int32, resultBundle: URL, attachmentsName: String) -> TestRunResult {
        let counts = attempt("read test counts") {
            try ResultParsing.testCounts(
                fromSummary: captureOutput(
                    XcresultTool.xcrunPath, XcresultTool.testSummaryArguments(bundle: resultBundle)))
        }
        let testsTree = attempt("read test results") {
            let data = try captureOutput(XcresultTool.xcrunPath, XcresultTool.testsArguments(bundle: resultBundle))
            return (
                failures: try ResultParsing.testFailures(fromTests: data),
                caseResults: try ResultParsing.testCaseResults(fromTests: data)
            )
        }
        let attachments = exportFailureAttachments(resultBundle: resultBundle, attachmentsName: attachmentsName)
        return TestRunResult(
            exitStatus: exitStatus, counts: counts, failures: testsTree?.failures, caseResults: testsTree?.caseResults,
            attachments: attachments)
    }

    private func makeSummary(of run: TestRunResult) -> ResultSummary {
        var summary = ResultSummary(counts: run.counts, failures: run.failures ?? [])
        summary.failureScreenshots = run.attachments.map(\.path)
        summary.failurePreviews = makeFailurePreviews(for: summary.failureScreenshots)
        return summary
    }

    private func makeFailurePreviews(for screenshots: [String]) -> [String]? {
        let previews = attempt("create failure previews") {
            FailurePreviews.make(forAttachments: screenshots, in: resultsDirectory, onSkippedAttachment: log)
        }
        return previews?.isEmpty == false ? previews : nil
    }

    private func exportFailureAttachments(resultBundle: URL, attachmentsName: String) -> [FailureAttachment] {
        let attachmentsDirectory = resultsDirectory.appending(path: attachmentsName, directoryHint: .isDirectory)
        let attachments = attempt("export attachments") {
            try FileManager.default.createDirectory(at: attachmentsDirectory, withIntermediateDirectories: true)
            _ = try captureOutput(
                XcresultTool.xcrunPath,
                XcresultTool.exportAttachmentsArguments(bundle: resultBundle, outputDirectory: attachmentsDirectory))
            let manifest = try Data(contentsOf: attachmentsDirectory.appending(path: "manifest.json"))
            return try ResultParsing.failureAttachments(fromManifest: manifest, attachmentsDirectoryName: attachmentsName)
        }
        return attachments ?? []
    }
}

// MARK: - Test outcome

extension JobExecution {
    /// Counts exist even when a crash made the run fail without a failed test; without counts the
    /// run produced nothing to report.
    func makeTestVerdict(exitStatus: Int32, summary: ResultSummary) -> JobVerdict {
        let failedCount = summary.counts?.failed ?? 0
        if exitStatus == 0 && failedCount == 0 {
            let total = summary.counts.map { ": \($0.total)" } ?? ""
            return JobVerdict(outcome: .passed, message: "Tests passed\(total)", summary: summary)
        }
        guard let counts = summary.counts else {
            return JobVerdict(outcome: .error, message: "Test run produced no results", summary: summary)
        }
        return JobVerdict(
            outcome: .testsFailed, message: "Tests failed: \(counts.failed) of \(counts.total)", summary: summary)
    }
}
