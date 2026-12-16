import AppKit
import UICore

struct LaunchedApp: Encodable {
    let pid: Int32
    let bundleID: String
}

enum AppLifecycle {
    private static let launchTimeoutSeconds = 15.0
    private static let gracefulTerminationSeconds = 5.0
    private static let forcedTerminationSeconds = 2.0
    private static let pollIntervalSeconds = 0.2

    /// Starts a new instance with `open -n` and finds it as the process of the app's bundle id whose
    /// executable is inside the app and whose pid did not exist before the launch.
    static func launch(_ request: LaunchRequest) throws -> LaunchedApp {
        let appURL = URL(filePath: request.appPath).resolvingSymlinksInPath()
        guard let bundleID = Bundle(url: appURL)?.bundleIdentifier else {
            throw MacUIError.invalidInput("\(request.appPath) is not an app bundle with a bundle identifier")
        }
        let homeURL = URL(filePath: request.homePath)
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: request.outputLogPath) {
            FileManager.default.createFile(atPath: request.outputLogPath, contents: nil)
        }
        let pidsBeforeLaunch = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier))

        try runOpen(request)

        let deadline = Date().addingTimeInterval(launchTimeoutSeconds)
        while Date() < deadline {
            let newInstance = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                !pidsBeforeLaunch.contains($0.processIdentifier)
                    && ($0.executableURL?.resolvingSymlinksInPath().path.hasPrefix(appURL.path + "/") ?? false)
            }
            if let newInstance { return LaunchedApp(pid: newInstance.processIdentifier, bundleID: bundleID) }
            Thread.sleep(forTimeInterval: pollIntervalSeconds)
        }
        throw MacUIError.internalFailure("\(request.appPath) did not start within \(Int(launchTimeoutSeconds)) s")
    }

    /// Asks the app to quit, and forces it after a grace period.
    static func terminate(pid: Int32) throws {
        guard let application = NSRunningApplication(processIdentifier: pid) else { return }
        application.terminate()
        if waitUntilExited(pid: pid, seconds: gracefulTerminationSeconds) { return }
        application.forceTerminate()
        if !waitUntilExited(pid: pid, seconds: forcedTerminationSeconds) {
            throw MacUIError.internalFailure("Process \(pid) is still running after forceTerminate")
        }
    }

    /// Polls the process itself: `NSRunningApplication.isTerminated` is updated through the main run
    /// loop, which this command line tool never runs, so it would stay false after the process exits.
    private static func waitUntilExited(pid: Int32, seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !hasExited(pid: pid) && Date() < deadline {
            Thread.sleep(forTimeInterval: pollIntervalSeconds)
        }
        return hasExited(pid: pid)
    }

    private static func hasExited(pid: Int32) -> Bool {
        kill(pid, 0) == -1 && errno == ESRCH
    }

    private static func runOpen(_ request: LaunchRequest) throws {
        let open = Process()
        open.executableURL = URL(filePath: "/usr/bin/open")
        open.arguments =
            [
                "-n", "-a", request.appPath, "--stdout", request.outputLogPath, "--stderr", request.outputLogPath,
                "--env", "CFFIXED_USER_HOME=\(request.homePath)", "--env", "OS_ACTIVITY_DT_MODE=YES",
            ] + (request.arguments.isEmpty ? [] : ["--args"] + request.arguments)
        let errorPipe = Pipe()
        open.standardOutput = FileHandle.nullDevice
        open.standardError = errorPipe
        try open.run()
        open.waitUntilExit()
        guard open.terminationStatus == 0 else {
            let message = String(decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw MacUIError.internalFailure(
                "open failed with status \(open.terminationStatus): \(message.trimmingCharacters(in: .whitespacesAndNewlines))"
            )
        }
    }
}
