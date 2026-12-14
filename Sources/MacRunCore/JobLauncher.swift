import Foundation

public enum JobLauncherError: Error, CustomStringConvertible {
    case launchctlFailed(arguments: [String], exitStatus: Int32, standardError: String)

    public var description: String {
        switch self {
        case .launchctlFailed(let arguments, let exitStatus, let standardError):
            "launchctl \(arguments.joined(separator: " ")) failed with exit status \(exitStatus): \(standardError)"
        }
    }
}

/// Runs jobs as launchd jobs in the user's GUI (Aqua) domain so they outlive the submitting SSH session.
public struct JobLauncher: Sendable {
    private static let launchctlPath = "/bin/launchctl"
    private static let launchctlNoSuchProcessStatus: Int32 = 3
    private static let launchctlCouldNotFindServiceStatus: Int32 = 113
    private static let secondsLaunchdWaitsBeforeKillingJob = 20

    private let store: JobStore
    private let userID: uid_t

    public init(store: JobStore, userID: uid_t = getuid()) {
        self.store = store
        self.userID = userID
    }

    public static func label(for id: JobID) -> String {
        "dev.macnode.job.\(id)"
    }

    public func makePlist(for id: JobID, executablePath: String) throws -> Data {
        let logPath = store.files(for: id).log.path
        let plist: [String: Any] = [
            "Label": Self.label(for: id),
            "ProgramArguments": [executablePath, "run-job", id.rawValue],
            "RunAtLoad": true,
            "LaunchOnlyOnce": true,
            "ExitTimeOut": Self.secondsLaunchdWaitsBeforeKillingJob,
            // Builds must not be throttled as background work.
            "ProcessType": "Interactive",
            "EnvironmentVariables": ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"],
            // Keeps the output of a crash that happens before the runner starts logging.
            "StandardOutPath": logPath,
            "StandardErrorPath": logPath,
        ]
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    public func launch(_ id: JobID, executablePath: String) throws {
        let plistFile = store.files(for: id).launchdPlist
        try makePlist(for: id, executablePath: executablePath).write(to: plistFile, options: .atomic)
        let output = try runLaunchctl(["bootstrap", guiDomain, plistFile.path])
        guard output.exitStatus == 0 else { throw failure(of: ["bootstrap", guiDomain, plistFile.path], output) }
    }

    /// Returns false when launchd had no such job, which is the normal case once a job has finished.
    @discardableResult
    public func stop(_ id: JobID) throws -> Bool {
        let arguments = ["bootout", "\(guiDomain)/\(Self.label(for: id))"]
        let output = try runLaunchctl(arguments)
        switch output.exitStatus {
        case 0: return true
        case Self.launchctlNoSuchProcessStatus, Self.launchctlCouldNotFindServiceStatus: return false
        default: throw failure(of: arguments, output)
        }
    }

    private var guiDomain: String { "gui/\(userID)" }

    private func runLaunchctl(_ arguments: [String]) throws -> ProcessOutput {
        try ProcessRunner.run(Self.launchctlPath, arguments)
    }

    private func failure(of arguments: [String], _ output: ProcessOutput) -> JobLauncherError {
        .launchctlFailed(
            arguments: arguments,
            exitStatus: output.exitStatus,
            standardError: String(decoding: output.standardError, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}
