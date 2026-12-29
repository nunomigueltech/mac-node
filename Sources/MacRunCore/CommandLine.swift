import Foundation
import UICore

/// Process exit codes of `mac-run` itself. `--follow` instead exits with the job's own exit code.
public enum CommandLineError: Error, Equatable, CustomStringConvertible {
    case usage(String)
    case invalidInput(String)
    case internalFailure(String)
    /// A resource, a starting session or another action is in the way; trying again later may work.
    case busy(String)
    /// macui's target guard refused to act outside the app under test.
    case refused(String)

    init(_ error: OptionError) {
        switch error {
        case .usage(let message): self = .usage(message)
        case .invalidInput(let message): self = .invalidInput(message)
        }
    }

    public var exitCode: Int32 {
        switch self {
        case .usage: 64
        case .invalidInput: 65
        case .internalFailure: 70
        case .busy: 75
        case .refused: 77
        }
    }

    public var description: String {
        switch self {
        case .usage(let message), .invalidInput(let message), .internalFailure(let message), .busy(let message),
            .refused(let message):
            message
        }
    }
}

extension ParsedOptions {
    init(_ tokens: ArraySlice<String>, spec: OptionSpec, subcommand: String, positionalCount: Int) throws {
        try self.init(
            tokens, spec: spec, command: subcommand, invocation: "mac-run \(subcommand)", positionalCount: positionalCount)
    }
}

struct GarbageCollectionRequest: Equatable {
    let schedule: GarbageCollectionSchedule
    let isDryRun: Bool
    let goneWorkspaces: [WorkspaceID]
}

struct JobQuery: Equatable {
    let id: JobID
    let waitSeconds: Int
    let logOffset: UInt64
    let maxLogBytes: Int
}

enum Command: Equatable {
    case help(String)
    case workspaceInit(sourcePath: String, branch: String?, client: ClientKind?)
    case workspaces
    case submit(workspace: WorkspaceID, request: JobRequest)
    case job(JobQuery)
    case followJob(JobID, logOffset: UInt64)
    case results(JobID)
    case cancel(JobID)
    case status
    case simsSetup
    case runJob(JobID)
    case sessionStart(SessionStartRequest)
    case session(SessionQuery)
    case sessionEnd(SessionID)
    case runSession(SessionID)
    case ui(UIRequest)
    case gc(GarbageCollectionRequest)
    case drain(isResume: Bool)
    case reap
    case doctor(isInteractive: Bool)
}

/// Pure translation of argv into a validated `Command`. Nothing here touches the disk.
enum CommandParser {
    static let defaultLockWaitSeconds = 3600
    static let lockWaitSecondsRange = 0...7200
    static let waitSecondsRange = 0...60
    static let defaultMaxLogBytes = 65536
    static let maxLogBytesRange = 1...1_048_576

    static func parse(_ arguments: [String], now: Date) throws -> Command {
        do {
            return try parseValidated(arguments, now: now)
        } catch let error as OptionError {
            throw CommandLineError(error)
        }
    }

    private static func parseValidated(_ arguments: [String], now: Date) throws -> Command {
        guard let subcommand = arguments.first else {
            throw CommandLineError.usage("No subcommand given. Run 'mac-run --help' for the list.")
        }
        if subcommand == "--help" {
            return .help(Usage.general)
        }
        guard let usage = Usage.bySubcommand[subcommand] else {
            throw CommandLineError.usage("Unknown subcommand '\(subcommand)'. Run 'mac-run --help' for the list.")
        }
        let options = arguments.dropFirst()
        if options.contains("--help") {
            return .help(usage)
        }

        switch subcommand {
        case "workspace-init": return try parseWorkspaceInit(options)
        case "workspaces": return try parseWithoutArguments(options, subcommand: subcommand, command: .workspaces)
        case "submit": return try parseSubmit(options, now: now)
        case "job": return try parseJob(options)
        case "results": return .results(try parseJobID(options, subcommand: subcommand))
        case "cancel": return .cancel(try parseJobID(options, subcommand: subcommand))
        case "run-job": return .runJob(try parseJobID(options, subcommand: subcommand))
        case "sims-setup": return try parseWithoutArguments(options, subcommand: subcommand, command: .simsSetup)
        case "session-start": return try parseSessionStart(options)
        case "session": return try parseSession(options)
        case "session-end": return .sessionEnd(try parseSessionID(options, subcommand: subcommand))
        case "run-session": return .runSession(try parseSessionID(options, subcommand: subcommand))
        case "ui": return try parseUI(options)
        case "gc": return try parseGarbageCollection(options)
        case "drain": return try parseDrain(options)
        case "reap": return try parseWithoutArguments(options, subcommand: subcommand, command: .reap)
        case "doctor": return try parseDoctor(options)
        default: return try parseWithoutArguments(options, subcommand: subcommand, command: .status)
        }
    }

    private static func parseWithoutArguments(
        _ tokens: ArraySlice<String>, subcommand: String, command: Command
    ) throws -> Command {
        _ = try ParsedOptions(tokens, spec: OptionSpec(), subcommand: subcommand, positionalCount: 0)
        return command
    }

    private static func parseWorkspaceInit(_ tokens: ArraySlice<String>) throws -> Command {
        let spec = OptionSpec(valued: ["--source-path", "--branch", "--client"])
        let arguments = try ParsedOptions(tokens, spec: spec, subcommand: "workspace-init", positionalCount: 0)
        return .workspaceInit(
            sourcePath: try arguments.requiredAbsolutePath("--source-path"),
            branch: try arguments.freeFormValue("--branch"),
            client: try arguments.enumCase(ClientKind.self, "--client")
        )
    }

    private static func parseGarbageCollection(_ tokens: ArraySlice<String>) throws -> Command {
        let spec = OptionSpec(
            valued: ["--gone-workspace"], repeatable: ["--gone-workspace"],
            flags: ["--dry-run", "--nightly", "--weekly"])
        let arguments = try ParsedOptions(tokens, spec: spec, subcommand: "gc", positionalCount: 0)
        if arguments.hasFlag("--nightly") && arguments.hasFlag("--weekly") {
            throw CommandLineError.usage("--nightly and --weekly are mutually exclusive; pass only one")
        }
        let schedule: GarbageCollectionSchedule =
            arguments.hasFlag("--nightly") ? .nightly : arguments.hasFlag("--weekly") ? .weekly : .regular
        return .gc(
            GarbageCollectionRequest(
                schedule: schedule,
                isDryRun: arguments.hasFlag("--dry-run"),
                goneWorkspaces: try arguments.values("--gone-workspace").map {
                    try parseWorkspaceID($0, option: "--gone-workspace")
                }
            )
        )
    }

    private static func parseDrain(_ tokens: ArraySlice<String>) throws -> Command {
        let arguments = try ParsedOptions(
            tokens, spec: OptionSpec(flags: ["--resume"]), subcommand: "drain", positionalCount: 0)
        return .drain(isResume: arguments.hasFlag("--resume"))
    }

    private static func parseDoctor(_ tokens: ArraySlice<String>) throws -> Command {
        let arguments = try ParsedOptions(
            tokens, spec: OptionSpec(flags: ["--interactive"]), subcommand: "doctor", positionalCount: 0)
        return .doctor(isInteractive: arguments.hasFlag("--interactive"))
    }

    private static func parseWorkspaceID(_ text: String, option: String) throws -> WorkspaceID {
        guard let workspace = WorkspaceID(validating: text) else {
            throw CommandLineError.invalidInput(
                "Invalid value \"\(text)\" for \(option): expected the 16 hex digits printed by 'mac-run workspace-init'"
            )
        }
        return workspace
    }

    private static func parseSubmit(_ tokens: ArraySlice<String>, now: Date) throws -> Command {
        let spec = OptionSpec(
            valued: [
                "--workspace", "--action", "--platform", "--kind", "--subdir", "--workspace-file", "--project",
                "--scheme", "--device", "--only", "--test-timeout", "--client", "--lock-wait-seconds",
            ],
            repeatable: ["--only"],
            flags: ["--include-performance", "--clean"]
        )
        let arguments = try ParsedOptions(tokens, spec: spec, subcommand: "submit", positionalCount: 0)

        let workspace = try parseWorkspaceID(try arguments.requiredValue("--workspace"), option: "--workspace")
        let request = JobRequest(
            workspaceID: workspace.rawValue,
            action: try arguments.requiredEnumCase(JobAction.self, "--action"),
            platform: try arguments.requiredEnumCase(Platform.self, "--platform"),
            kind: try arguments.enumCase(TestKind.self, "--kind"),
            subdir: try arguments.relativePath("--subdir"),
            workspaceFile: try arguments.relativePath("--workspace-file"),
            project: try arguments.relativePath("--project"),
            scheme: try arguments.freeFormValue("--scheme"),
            device: try arguments.freeFormValue("--device"),
            only: try arguments.freeFormValues("--only"),
            includePerformance: arguments.hasFlag("--include-performance"),
            clean: arguments.hasFlag("--clean") ? true : nil,
            testTimeoutSeconds: try arguments.integer(
                "--test-timeout", in: XcodebuildInvocation.testTimeoutSecondsRange),
            client: try arguments.enumCase(ClientKind.self, "--client") ?? .agent,
            lockWaitSeconds: try arguments.integer("--lock-wait-seconds", in: lockWaitSecondsRange)
                ?? defaultLockWaitSeconds,
            submittedAt: now
        )
        try rejectInconsistentOptions(of: request)
        return .submit(workspace: workspace, request: request)
    }

    private static func rejectInconsistentOptions(of request: JobRequest) throws {
        switch request.action {
        case .build:
            if request.kind != nil {
                throw CommandLineError.invalidInput("--kind only applies to --action test; remove it for a build")
            }
        case .test:
            guard let kind = request.kind else {
                throw CommandLineError.usage("Missing --kind for --action test; use package, unit, ui, hidden-ui or all")
            }
            if request.platform == .macCatalyst {
                throw CommandLineError.invalidInput(
                    "--platform mac-catalyst only builds; it runs no tests. Use --action build and a live session, "
                        + "or test with --platform ios-sim")
            }
            if kind == .package { try rejectPackageTestOptions(of: request) }
            if kind == .hiddenUI && request.platform != .macos {
                throw CommandLineError.invalidInput("--kind hidden-ui runs on macOS only; use --platform macos")
            }
        }
        if request.workspaceFile != nil && request.project != nil {
            throw CommandLineError.invalidInput("--workspace-file and --project are mutually exclusive; pass only one")
        }
        if request.testTimeoutSeconds != nil && !(request.kind?.includesUITests ?? false) && request.kind != .hiddenUI {
            throw CommandLineError.invalidInput("--test-timeout only applies to --kind ui, hidden-ui or all; remove it")
        }
        if request.device != nil && request.platform != .iosSimulator {
            throw CommandLineError.invalidInput("--device only applies to --platform ios-sim; remove it for \(request.platform.rawValue)")
        }
    }

    private static func rejectPackageTestOptions(of request: JobRequest) throws {
        if request.platform != .macos {
            throw CommandLineError.invalidInput("--kind package runs swift test on macOS only; use --platform macos")
        }
        let conflictingOptions = [
            ("--workspace-file", request.workspaceFile != nil), ("--project", request.project != nil),
            ("--scheme", request.scheme != nil), ("--device", request.device != nil),
            ("--only", !request.only.isEmpty),
        ].filter(\.1).map(\.0)
        if let conflictingOption = conflictingOptions.first {
            throw CommandLineError.invalidInput(
                "\(conflictingOption) does not apply to --kind package; remove it (swift test runs the whole package)"
            )
        }
    }

    private static func parseJob(_ tokens: ArraySlice<String>) throws -> Command {
        let spec = OptionSpec(valued: ["--wait-seconds", "--log-offset", "--max-log-bytes"], flags: ["--follow"])
        let arguments = try ParsedOptions(tokens, spec: spec, subcommand: "job", positionalCount: 1)
        let id = try parseJobID(arguments.positional[0])
        let logOffset = try arguments.integer("--log-offset", in: 0...Int.max).map { UInt64($0) } ?? 0

        if arguments.hasFlag("--follow") {
            if arguments.value("--wait-seconds") != nil {
                throw CommandLineError.usage("--follow and --wait-seconds cannot be combined; --follow already waits")
            }
            return .followJob(id, logOffset: logOffset)
        }
        return .job(
            JobQuery(
                id: id,
                waitSeconds: try arguments.integer("--wait-seconds", in: waitSecondsRange) ?? 0,
                logOffset: logOffset,
                maxLogBytes: try arguments.integer("--max-log-bytes", in: maxLogBytesRange) ?? defaultMaxLogBytes
            )
        )
    }

    private static func parseJobID(_ tokens: ArraySlice<String>, subcommand: String) throws -> JobID {
        let arguments = try ParsedOptions(tokens, spec: OptionSpec(), subcommand: subcommand, positionalCount: 1)
        return try parseJobID(arguments.positional[0])
    }

    private static func parseJobID(_ text: String) throws -> JobID {
        guard let id = JobID(validating: text) else {
            throw CommandLineError.invalidInput(
                "Invalid job id \"\(text)\": expected YYYYMMDD-HHMMSS-xxxxxx as printed by 'mac-run submit'"
            )
        }
        return id
    }
}

enum Usage {
    static let bySubcommand: [String: String] = [
        "workspace-init": workspaceInit, "submit": submit, "job": job, "results": results,
        "cancel": cancel, "status": status, "sims-setup": simsSetup, "run-job": runJob,
        "session-start": sessionStart, "session": session, "session-end": sessionEnd, "run-session": runSession,
        "ui": ui, "workspaces": workspaces, "gc": gc, "drain": drain, "reap": reap, "doctor": doctor,
    ]

    static let general = """
        usage: mac-run <subcommand> [options]

        Subcommands:
          workspace-init  create or look up the workspace for a source directory
          submit          queue a build or test job
          job             show a job's state and log, or follow it
          results         show a finished job's summary
          cancel          cancel a job
          status          show locks, queued jobs, disk space, the Xcode version and memory pressure
          sims-setup      create or update the golden simulators (local only; refused over SSH)
          session-start   start an interactive UI session with the app of a finished job
          session         show a UI session's state, or wait for it to change
          session-end     end a UI session
          ui              act on the app of a UI session and return a screenshot
          workspaces      list the workspaces with their client and last use
          gc              delete old workspaces, results, records and caches to keep the disk free
          drain           stop accepting jobs and sessions for maintenance, or resume
          reap            end sessions whose keeper died and remove stale simulator copies
          doctor          check that the Mac is set up correctly

        Each subcommand prints one JSON object on stdout. 'mac-run <subcommand> --help' shows its options.
        """

    static let workspaceInit = """
        usage: mac-run workspace-init --source-path <absolute path> [--branch <name>] [--client agent|ci]

        An existing workspace keeps its client unless --client is given. Without it a new workspace belongs to agent.
        """

    static let workspaces = "usage: mac-run workspaces"

    static let gc = """
        usage: mac-run gc [--dry-run] [--nightly | --weekly] [--gone-workspace <id>]...

        --dry-run lists what would be deleted and changes nothing. --nightly and --weekly add their own rules and
        cannot be combined. --gone-workspace names a workspace whose source directory was deleted on the client.
        """

    static let drain = """
        usage: mac-run drain [--resume]

        Stops 'submit' and 'session-start' until 'mac-run drain --resume'. Prints the running jobs and active
        sessions; safe_to_restart is true when there are none.
        """

    static let reap = "usage: mac-run reap"
    static let doctor = """
        usage: mac-run doctor [--interactive]

        --interactive lets the macui permission check ask macOS to show its permission dialogs.
        """

    static let submit = """
        usage: mac-run submit --workspace <id> --action build|test --platform macos|ios-sim|mac-catalyst
                              [--kind package|unit|ui|hidden-ui|all] [--subdir <relative path>]
                              [--workspace-file <relative path> | --project <relative path>]
                              [--scheme <name>] [--device <name>] [--only <Target[/Class[/method]]>]...
                              [--include-performance] [--clean] [--test-timeout 1..600]
                              [--client agent|ci] [--lock-wait-seconds 0..7200]

        --kind is required for --action test and not allowed for build. --kind package needs
        --platform macos and none of --workspace-file, --project, --scheme, --device, --only.
        --kind hidden-ui runs the UI tests against hidden copies of the app, off the desktop (macOS, com.carrelwriter).
        --platform mac-catalyst only allows --action build: the app's iOS code built to run on the Mac, for a live session.
        --device needs --platform ios-sim. --test-timeout is the per-test time limit in seconds for
        --kind ui, hidden-ui and all (default 300). --clean moves the workspace's DerivedData to the trash before the job builds.
        Default --client agent, default --lock-wait-seconds 3600.
        """

    static let job = """
        usage: mac-run job <id> [--wait-seconds 0..60] [--log-offset <bytes>] [--max-log-bytes 1..1048576]
               mac-run job <id> --follow [--log-offset <bytes>]
        """

    static let results = "usage: mac-run results <id>"
    static let cancel = "usage: mac-run cancel <id>"
    static let status = "usage: mac-run status"
    static let simsSetup = """
        usage: mac-run sims-setup   (local only; refused over SSH)

        Creates or updates the golden simulators the iOS test pool clones. Run it when no iOS test is running.
        """
    static let runJob = "usage: mac-run run-job <id>   (internal; started by submit)"
}
