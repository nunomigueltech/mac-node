import Foundation

private let xunitFileNames = ["xunit.xml", "xunit-swift-testing.xml"]
private let packageTestTimeoutSeconds: TimeInterval = 600

extension JobExecution {
    /// Compiles under the build lock and runs the tests under a package slot, so that other jobs can build
    /// meanwhile.
    func runPackageTests(in packageDirectory: URL) throws -> JobVerdict {
        try ProjectDetection.requirePackageManifest(in: packageDirectory)
        let scratchDirectory = layout.packageScratchDirectory
        try buildPackageTests(in: packageDirectory, scratchDirectory: scratchDirectory)

        let slot = try acquireLock(Resource.packageSlots.map { locks.lock(for: $0) })
        defer { slot.release() }
        claimTemporaryFolder(slot.lock == locks.lock(for: .packageSlot1) ? .packageSlot1 : .packageSlot2)
        defer { releaseTemporaryFolder() }
        // Runs before the folder is emptied and the slot is released.
        defer { stopLeftoverScratchTests() }
        return try runBuiltPackageTests(in: packageDirectory, scratchDirectory: scratchDirectory)
    }

    /// `swift test` leaves its test processes running when it is killed. The job holds the workspace lock, so
    /// whatever runs from its scratch folders is left over.
    func stopLeftoverScratchTests() {
        for directory in layout.testScratchDirectories {
            desktop.stopProcesses(launchedWith: directory, log: log)
        }
    }

    private func buildPackageTests(in packageDirectory: URL, scratchDirectory: URL) throws {
        try holdingBuildLock {
            try setState(.building, "Building package tests")

            let arguments = XcodebuildInvocation.swiftBuildTests(
                packageDirectory: packageDirectory, scratchDirectory: scratchDirectory,
                cacheDirectory: paths.swiftPMCacheDirectory)
            guard try runCompile(XcodebuildInvocation.xcrunPath, arguments, in: packageDirectory) == 0 else {
                throw JobVerdict(outcome: .buildFailed, message: "The package did not build")
            }
        }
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
                timeoutSeconds: packageTestTimeoutSeconds,
                memoryGuard: makeTestMemoryGuard(watching: [scratchDirectory]))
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
        // With a non-zero exit, no counted test may be a crash, which the verdict below reports as failed.
        guard exitStatus != 0 || xunit.counts.total > 0 else {
            return JobVerdict(outcome: .error, message: "swift test ran no tests", summary: summary)
        }
        return makeTestVerdict(exitStatus: exitStatus, summary: summary)
    }
}

// MARK: - Orphans

extension MacRun {
    /// Stops the SwiftPM test processes of each workspace that no job holds: what a job left whose runner was
    /// killed or died.
    func stopOrphanedScratchTests() {
        let workspacesPrefix = paths.workspacesDirectory.path(percentEncoded: false)
        let arguments = desktop.readProcesses().flatMap { desktop.readLaunchArguments($0.pid) }
        let namedWorkspaces = Set(arguments.compactMap { argument -> String? in
            guard let prefix = argument.range(of: workspacesPrefix) else { return nil }
            return String(argument[prefix.upperBound...].prefix { $0 != "/" })
        })
        for workspaceID in namedWorkspaces.sorted().compactMap({ WorkspaceID(validating: $0) }) {
            stopOrphanedScratchTests(inWorkspace: workspaceID)
        }
    }

    /// Leaves a held workspace alone, and holds its lock while its processes are stopped. A failure is reported
    /// on standard error.
    func stopOrphanedScratchTests(inWorkspace workspaceID: WorkspaceID) {
        do {
            let layout = workspaceStore.layout(for: workspaceID)
            var workspaceLock: HeldLock?
            // Taking the lock of a deleted workspace would create its folder again, and no job can hold it.
            if FileManager.default.fileExists(atPath: layout.directory.path(percentEncoded: false)) {
                let lock = LockTable(paths: paths).workspaceLock(workspaceID: workspaceID.rawValue)
                workspaceLock = try LockAcquisition.tryAcquire(lock, holder: nil)
                if workspaceLock == nil { return }
            }
            defer { workspaceLock?.release() }
            for directory in layout.testScratchDirectories {
                desktop.stopProcesses(launchedWith: directory) { reportOnStandardError("mac-run: \($0)") }
            }
        } catch {
            reportOnStandardError(
                "mac-run: cannot stop leftover tests of \(workspaceID.rawValue): \(describeForUser(error))")
        }
    }
}
