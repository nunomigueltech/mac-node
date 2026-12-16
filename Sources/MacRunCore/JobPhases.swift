import Foundation

struct XcodeProject {
    let directory: URL
    let context: XcodebuildContext
}

private struct TestDestination {
    let argument: String
    /// The pool copy the tests run on; nil on macOS.
    var simulatorCopy: PooledSimulator?
}

private let xunitFileNames = ["xunit.xml", "xunit-swift-testing.xml"]
private let xctestrunClockSkewAllowanceSeconds: TimeInterval = 2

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
    func runBuild(of project: XcodeProject) throws -> JobVerdict {
        let buildLock = try acquireLock([locks.lock(for: .build)])
        defer { buildLock.release() }
        try setState(.building, "Building \(project.context.scheme)")

        let resultBundle = resultsDirectory.appending(path: "build.xcresult")
        try buildOrThrowFailure(XcodebuildInvocation.build(project.context, resultBundle: resultBundle), project, resultBundle)
        return JobVerdict(outcome: .passed, message: "Build succeeded")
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
    func runPackageTests(in packageDirectory: URL) throws -> JobVerdict {
        try ProjectDetection.requirePackageManifest(in: packageDirectory)
        let buildLock = try acquireLock([locks.lock(for: .build)])
        defer { buildLock.release() }
        try setState(.testing, "Running package tests")

        let xunitOutput = resultsDirectory.appending(path: "xunit.xml")
        let arguments = XcodebuildInvocation.swiftTest(
            packageDirectory: packageDirectory,
            scratchDirectory: layout.derivedDataDirectory.appending(path: "SwiftPM", directoryHint: .isDirectory),
            cacheDirectory: paths.swiftPMCacheDirectory,
            xunitOutput: xunitOutput,
            includePerformance: request.includePerformance
        )
        let exitStatus = try runLogged(XcodebuildInvocation.xcrunPath, arguments, in: packageDirectory)

        let documents = try xunitFileNames
            .map { resultsDirectory.appending(path: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
            .map { try Data(contentsOf: $0) }
        guard !documents.isEmpty else {
            return JobVerdict(outcome: .buildFailed, message: "swift test produced no results; the package did not build")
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
        try setState(.testing, "Running \(kind.rawValue) tests")
        // XCUITest starts the app through LaunchServices, so it outlives xcodebuild, a failed run and a cancel.
        defer { if isMacUITestRun(kind) { desktop.stopProcesses(inside: stageDirectory, log: log) } }
        var windowCountsBeforeTests: [String: Int] = [:]
        if isMacUITestRun(kind) {
            // With mac-desktop held, nothing in the stage is legitimately running. A leftover copy of the app under
            // test would sit in front of the new one and take the test's clicks.
            desktop.stopProcesses(inside: paths.stageRoot, log: log)
            try desktop.requireNoSystemDialog()
            windowCountsBeforeTests = desktop.readWindowCounts()
            desktop.hideOtherApps(except: nil, log: log)
        }

        let destination = try chooseDestination(holding: testLock)
        defer { destination.simulatorCopy.map(simulatorPool.checkIn) }
        let skipTesting = findPerformanceTests(in: xctestrun, destination: destination)

        let resultBundle = resultsDirectory.appending(path: "test.xcresult")
        let arguments = XcodebuildInvocation.testWithoutBuilding(
            xctestrun: xctestrun,
            destination: destination.argument,
            resultBundle: resultBundle,
            onlyTesting: onlyTesting,
            skipTesting: skipTesting,
            isSerial: TestPlanning.runsSerially(kind, platform: request.platform),
            testTimeoutSeconds: kind.includesUITests
                ? request.testTimeoutSeconds ?? XcodebuildInvocation.defaultTestTimeoutSeconds : nil
        )
        let exitStatus = try runLogged(XcodebuildInvocation.xcodebuildPath, arguments, in: project.directory)
        var summary = summarizeTestRun(resultBundle: resultBundle)
        if isMacUITestRun(kind) { summary.warnings = warnAboutWindowsLeftOpen(since: windowCountsBeforeTests) }
        return makeTestVerdict(exitStatus: exitStatus, summary: summary)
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
        let buildLock = try acquireLock([locks.lock(for: .build)])
        defer { buildLock.release() }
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

    /// Performance tests are skipped unless requested. A failed enumeration skips nothing.
    private func findPerformanceTests(in xctestrun: URL, destination: TestDestination) -> [String] {
        guard !request.includePerformance else { return [] }
        let enumerationFile = resultsDirectory.appending(path: "tests.json")
        let identifiers = attempt("enumerate tests, so performance tests will run") {
            _ = try captureOutput(
                XcodebuildInvocation.xcodebuildPath,
                XcodebuildInvocation.enumerateTests(
                    xctestrun: xctestrun, destination: destination.argument, outputFile: enumerationFile))
            return try TestPlanning.testIdentifiers(fromEnumeration: Data(contentsOf: enumerationFile))
        }
        let performanceTests = TestPlanning.performanceTests(in: identifiers ?? [])
        log("Skipping \(performanceTests.count) performance test(s)")
        return performanceTests
    }

    private func summarizeTestRun(resultBundle: URL) -> ResultSummary {
        var summary = ResultSummary()
        summary.counts = attempt("read test counts") {
            try ResultParsing.testCounts(
                fromSummary: captureOutput(
                    XcresultTool.xcrunPath, XcresultTool.testSummaryArguments(bundle: resultBundle)))
        }
        summary.failures =
            attempt("read test failures") {
                try ResultParsing.testFailures(
                    fromTests: captureOutput(
                        XcresultTool.xcrunPath, XcresultTool.testsArguments(bundle: resultBundle)))
            } ?? []
        summary.failureScreenshots = exportFailureScreenshots(resultBundle: resultBundle)
        summary.failurePreviews = makeFailurePreviews(for: summary.failureScreenshots)
        return summary
    }

    private func makeFailurePreviews(for screenshots: [String]) -> [String]? {
        let previews = attempt("create failure previews") {
            FailurePreviews.make(forAttachments: screenshots, in: resultsDirectory, onSkippedAttachment: log)
        }
        return previews?.isEmpty == false ? previews : nil
    }

    private func exportFailureScreenshots(resultBundle: URL) -> [String] {
        let attachmentsName = "attachments"
        let attachmentsDirectory = resultsDirectory.appending(path: attachmentsName, directoryHint: .isDirectory)
        let screenshots = attempt("export attachments") {
            try FileManager.default.createDirectory(at: attachmentsDirectory, withIntermediateDirectories: true)
            _ = try captureOutput(
                XcresultTool.xcrunPath,
                XcresultTool.exportAttachmentsArguments(bundle: resultBundle, outputDirectory: attachmentsDirectory))
            let manifest = try Data(contentsOf: attachmentsDirectory.appending(path: "manifest.json"))
            return try ResultParsing.failureScreenshots(fromManifest: manifest, attachmentsDirectoryName: attachmentsName)
        }
        return screenshots ?? []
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
