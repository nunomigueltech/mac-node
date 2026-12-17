import Foundation
import MacRunCore

public enum DispatchDecision: Equatable {
    /// `arguments[0]` is argv[0] for the executed program.
    case execute(executablePath: String, arguments: [String])
    case refuse(reason: String)
}

public struct DispatchPolicy {
    /// `run-session` (like `run-job`) is internal: only `session-start` may start a keeper.
    public static let allowedMacRunSubcommands = [
        "workspace-init", "submit", "job", "results", "cancel", "status",
        "session-start", "session", "session-end", "ui",
        "workspaces", "gc", "drain", "reap", "doctor",
    ]

    public let executableDirectory: URL
    public let workspacesRoot: String

    public init(
        executableDirectory: URL,
        workspacesRoot: String = MacTestPaths.production.workspacesDirectory.path
    ) {
        self.executableDirectory = executableDirectory
        self.workspacesRoot = workspacesRoot
    }

    public func decide(originalCommand: String?) -> DispatchDecision {
        guard let originalCommand else {
            return .refuse(reason: "no command given; interactive logins are not allowed")
        }

        let words: [String]
        do {
            words = try CommandSplitter.split(originalCommand)
        } catch let refusal as CommandSplitter.Refusal {
            return .refuse(reason: refusal.reason)
        } catch {
            return .refuse(reason: "\(error)")
        }

        guard let program = words.first else {
            return .refuse(reason: "empty command")
        }
        let subcommand = words.dropFirst().first

        switch program {
        case "mac-run":
            return decideMacRun(words: words, subcommand: subcommand)
        case "rsync":
            return decideRsync(subcommand: subcommand)
        default:
            return .refuse(reason: "command '\(program)' is not allowed")
        }
    }

    private func decideMacRun(words: [String], subcommand: String?) -> DispatchDecision {
        guard let subcommand, Self.allowedMacRunSubcommands.contains(subcommand) else {
            let allowed = Self.allowedMacRunSubcommands.joined(separator: ", ")
            return .refuse(reason: "mac-run subcommand must be one of: \(allowed)")
        }
        let macRunPath = executableDirectory.appending(path: "mac-run").path
        return .execute(executablePath: macRunPath, arguments: ["mac-run"] + words.dropFirst())
    }

    /// rrsync reads SSH_ORIGINAL_COMMAND itself, so only its restriction directory is passed.
    /// The rrsync beside this executable is a copy configured to run Homebrew's rsync.
    private func decideRsync(subcommand: String?) -> DispatchDecision {
        guard subcommand == "--server" else {
            return .refuse(reason: "rsync is only allowed as 'rsync --server'")
        }
        return .execute(
            executablePath: executableDirectory.appending(path: "rrsync").path,
            arguments: ["rrsync", "-no-lock", workspacesRoot]
        )
    }
}
