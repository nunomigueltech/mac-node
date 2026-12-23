import Foundation
import UICore
import XCDriverCore

/// The `xcodebuild` run that hosts the XCTest driver of one session. `xcodebuild` is a child of the keeper and
/// runs on its own thread; this is what the keeper learns about it.
final class XCTestDriverRun: @unchecked Sendable {
    private let condition = NSCondition()
    private var launchedProcessID: Int32?
    private var exitSummaryText: String?

    var processID: Int32? { condition.withLock { launchedProcessID } }

    /// Says how `xcodebuild` ended once it has, such as "exited with status 65".
    var exitSummary: String? { condition.withLock { exitSummaryText } }

    func recordLaunch(processID: Int32) {
        condition.withLock { launchedProcessID = processID }
    }

    func recordExit(summary: String) {
        condition.withLock {
            exitSummaryText = summary
            condition.broadcast()
        }
    }

    /// Returns whether `xcodebuild` has ended, waiting up to `seconds` for it.
    func waitForExit(seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        return condition.withLock {
            while exitSummaryText == nil {
                guard condition.wait(until: deadline) else { return false }
            }
            return true
        }
    }
}

/// Edits `.xctestrun` files. The one of a session is the build's template with the session's folder and time limit
/// added; it sits in the copied products folder, so `xcodebuild` resolves the template's `__TESTROOT__` to that
/// folder itself.
enum XCTestRunFile {
    static let fileName = "MacNodeXCDriver.xctestrun"
    private static let environmentKey = "TestingEnvironmentVariables"

    static func make(
        fromTemplate template: Data, driverDirectory: String, maxSeconds: Int
    ) throws -> Data {
        guard let targets = try PropertyListSerialization.propertyList(from: template, format: nil) as? [String: Any]
        else {
            throw CommandLineError.internalFailure("The XCTest driver's .xctestrun is not a property list dictionary")
        }
        var written: [String: Any] = [:]
        var isTestTargetFound = false
        for (key, value) in targets {
            guard var target = value as? [String: Any], let environment = target[environmentKey] as? [String: Any]
            else {
                written[key] = value
                continue
            }
            isTestTargetFound = true
            target[environmentKey] = environment.merging(
                [DriverWire.directoryVariable: driverDirectory, DriverWire.maxSecondsVariable: String(maxSeconds)]
            ) { _, added in added }
            written[key] = target
        }
        guard isTestTargetFound else {
            throw CommandLineError.internalFailure("The XCTest driver's .xctestrun has no test target with \(environmentKey)")
        }
        return try PropertyListSerialization.data(fromPropertyList: written, format: .xml, options: 0)
    }

    /// The file with `variables` added to the environment of the app under test of every UI test target. Reads
    /// both format versions (see `TestPlanning.testTargets`).
    static func addingUITargetAppEnvironment(_ variables: [String: String], to xctestrun: Data) throws -> Data {
        guard var root = try PropertyListSerialization.propertyList(from: xctestrun, format: nil) as? [String: Any]
        else {
            throw CommandLineError.internalFailure("The .xctestrun is not a property list dictionary")
        }
        func addingVariables(to target: [String: Any]) -> [String: Any] {
            guard target["UITargetAppPath"] != nil else { return target }
            let environmentKey = "UITargetAppEnvironmentVariables"
            let environment = target[environmentKey] as? [String: Any] ?? [:]
            var target = target
            target[environmentKey] = environment.merging(variables) { _, added in added }
            return target
        }
        if let configurations = root["TestConfigurations"] as? [[String: Any]] {
            root["TestConfigurations"] = configurations.map { configuration in
                var configuration = configuration
                let targets = configuration["TestTargets"] as? [[String: Any]] ?? []
                configuration["TestTargets"] = targets.map(addingVariables)
                return configuration
            }
        } else {
            root = root.mapValues { value in (value as? [String: Any]).map(addingVariables) ?? value }
        }
        return try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
    }
}

extension AppControl {
    /// How long a session's driver gets to answer its first `hello`, and how long one try waits.
    static let xcTestDriverStartSeconds: TimeInterval = 60
    static let xcTestDriverHelloAttemptSeconds: TimeInterval = 3
    private static let xcTestDriverHelloPauseSeconds: TimeInterval = 0.2
    /// How long teardown waits for `xcodebuild` to end after `stop`, and after SIGTERM.
    static let xcTestDriverStopSeconds: TimeInterval = 10
    private static let xcTestDriverTerminateSeconds: TimeInterval = 5
    private static let xcodebuildLogTailLines = 8
    private static let xcodebuildLogTailCharacters = 800

    private var xcTestDriverTestRunTemplate: URL {
        executableDirectory.appending(path: "xcdriver").appending(path: XCTestRunFile.fileName)
    }

    /// The driver must sit beside `mac-run`: it is built with it and has no other source.
    func requireInstalledXCTestDriver() throws {
        guard FileManager.default.fileExists(atPath: xcTestDriverTestRunTemplate.path) else {
            throw CommandLineError.internalFailure(
                "The XCTest driver is not installed beside mac-run (\(xcTestDriverTestRunTemplate.path)). "
                    + XCTestDriverClient.fallbackAdvice)
        }
    }

    /// Starts the driver for the session and returns once it has answered `hello`. It runs from a copy on the
    /// internal disk, in the session's folder, so the session's cleanup also stops a leftover runner. On failure
    /// nothing of it is left running and the error says why and what to do instead.
    func startXCTestDriver(files: SessionFiles, maxSeconds: Int, log: (String) -> Void) throws
        -> XCTestDriverRun
    {
        let run = XCTestDriverRun()
        do {
            try FileManager.default.createDirectory(at: files.xcTestDriverDirectory, withIntermediateDirectories: true)
            try copyDirectory(
                executableDirectory.appending(path: "xcdriver"), to: files.xcTestDriverProducts, describedAs: "the XCTest driver")
            try writeXCTestDriverTestRun(files: files, maxSeconds: maxSeconds)
            launchXcodebuildForDriver(run, files: files)
            try waitUntilXCTestDriverAnswers(run, files: files)
        } catch {
            stopXCTestDriver(run, files: files, log: log)
            throw CommandLineError.internalFailure(
                "The XCTest driver did not start: \(describeForUser(error))\(xcodebuildLogTail(of: files)). "
                    + XCTestDriverClient.fallbackAdvice)
        }
        return run
    }

    /// Asks the driver to stop by creating its `stop` file, waits for `xcodebuild` to end and terminates it when
    /// it does not. Never fails.
    func stopXCTestDriver(_ run: XCTestDriverRun, files: SessionFiles, log: (String) -> Void) {
        FileManager.default.createFile(atPath: files.xcTestDriverStopFile.path, contents: Data())
        guard !run.waitForExit(seconds: Self.xcTestDriverStopSeconds) else { return }
        guard let processID = run.processID, processID > 1 else { return }
        log("xcodebuild of the XCTest driver (pid \(processID)) is still running \(Int(Self.xcTestDriverStopSeconds)) s after stop; sending SIGTERM")
        kill(processID, SIGTERM)
        _ = run.waitForExit(seconds: Self.xcTestDriverTerminateSeconds)
    }

    private func writeXCTestDriverTestRun(files: SessionFiles, maxSeconds: Int) throws {
        let template = try Data(contentsOf: xcTestDriverTestRunTemplate)
        let testRun = try XCTestRunFile.make(
            fromTemplate: template, driverDirectory: files.xcTestDriverDirectory.path, maxSeconds: maxSeconds)
        try testRun.write(to: files.xcTestDriverTestRun, options: .atomic)
    }

    private func launchXcodebuildForDriver(_ run: XCTestDriverRun, files: SessionFiles) {
        let arguments = [
            "test-without-building", "-xctestrun", files.xcTestDriverTestRun.path, "-destination", "platform=macOS",
            "-derivedDataPath", files.xcTestDriverDerivedData.path,
            "-test-timeouts-enabled", "NO", "-resultBundlePath", files.xcTestDriverResultBundle.path,
        ]
        let tools = tools
        let logFile = files.xcTestDriverLog
        Thread.detachNewThread {
            do {
                let status = try tools.runAppendingOutput(
                    XcodebuildInvocation.xcodebuildPath, arguments, currentDirectory: nil, logFile: logFile,
                    additionalEnvironment: TemporaryFolder.desktop.environment,
                    onLaunch: { run.recordLaunch(processID: $0) })
                run.recordExit(summary: "xcodebuild exited with status \(status)")
            } catch {
                run.recordExit(summary: "xcodebuild could not run: \(describeForUser(error))")
            }
        }
    }

    private func waitUntilXCTestDriverAnswers(_ run: XCTestDriverRun, files: SessionFiles) throws {
        let client = XCTestDriverClient(requestFile: files.xcTestDriverRequestFile)
        let deadline = now().addingTimeInterval(Self.xcTestDriverStartSeconds)
        var lastProblem = "no answer yet"
        while now() < deadline {
            if let exitSummary = run.exitSummary { throw CommandLineError.internalFailure(exitSummary) }
            do {
                let answer = try client.exchange(.hello, replyTimeoutSeconds: Self.xcTestDriverHelloAttemptSeconds)
                if answer.exitCode == 0 { return }
                lastProblem = answer.message ?? "the answer to hello had exit code \(answer.exitCode)"
            } catch let failure as XCTestDriverClient.TransportFailure {
                lastProblem = failure.description
            }
            pause(Self.xcTestDriverHelloPauseSeconds)
        }
        throw CommandLineError.internalFailure(
            "the driver did not answer within \(Int(Self.xcTestDriverStartSeconds)) s (\(lastProblem))")
    }

    /// The end of `xcodebuild.log` as `; xcodebuild.log ends: ...`, or nothing when it has no text.
    private func xcodebuildLogTail(of files: SessionFiles) -> String {
        guard let log = try? String(contentsOf: files.xcTestDriverLog, encoding: .utf8) else { return "" }
        let lastLines = log.split(whereSeparator: \.isNewline).suffix(Self.xcodebuildLogTailLines).joined(separator: " | ")
        guard !lastLines.isEmpty else { return "" }
        return "; xcodebuild.log ends: " + String(lastLines.suffix(Self.xcodebuildLogTailCharacters))
    }
}
