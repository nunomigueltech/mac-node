import Foundation

/// Process exit codes of `mac-run` itself. `--follow` instead exits with the job's own exit code.
public enum CommandLineError: Error, Equatable, CustomStringConvertible {
    case usage(String)
    case invalidInput(String)
    case internalFailure(String)
    /// A resource, a starting session or another action is in the way; trying again later may work.
    case busy(String)
    /// macui's target guard refused to act outside the app under test.
    case refused(String)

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

struct JobQuery: Equatable {
    let id: JobID
    let waitSeconds: Int
    let logOffset: UInt64
    let maxLogBytes: Int
}

enum Command: Equatable {
    case help(String)
    case workspaceInit(sourcePath: String, branch: String?)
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
}

/// Pure translation of argv into a validated `Command`. Nothing here touches the disk.
enum CommandParser {
    static let defaultLockWaitSeconds = 1200
    static let lockWaitSecondsRange = 0...7200
    static let waitSecondsRange = 0...60
    static let defaultMaxLogBytes = 65536
    static let maxLogBytesRange = 1...1_048_576

    static func parse(_ arguments: [String], now: Date) throws -> Command {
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
        default: return try parseWithoutArguments(options, subcommand: subcommand, command: .status)
        }
    }

    private static func parseWithoutArguments(
        _ tokens: ArraySlice<String>, subcommand: String, command: Command
    ) throws -> Command {
        _ = try ParsedArguments(tokens, spec: OptionSpec(), subcommand: subcommand, positionalCount: 0)
        return command
    }

    private static func parseWorkspaceInit(_ tokens: ArraySlice<String>) throws -> Command {
        let spec = OptionSpec(valued: ["--source-path", "--branch"])
        let arguments = try ParsedArguments(tokens, spec: spec, subcommand: "workspace-init", positionalCount: 0)
        return .workspaceInit(
            sourcePath: try arguments.requiredAbsolutePath("--source-path"),
            branch: try arguments.freeFormValue("--branch")
        )
    }

    private static func parseSubmit(_ tokens: ArraySlice<String>, now: Date) throws -> Command {
        let spec = OptionSpec(
            valued: [
                "--workspace", "--action", "--platform", "--kind", "--subdir", "--workspace-file", "--project",
                "--scheme", "--device", "--only", "--client", "--lock-wait-seconds",
            ],
            repeatable: ["--only"],
            flags: ["--include-performance"]
        )
        let arguments = try ParsedArguments(tokens, spec: spec, subcommand: "submit", positionalCount: 0)

        let workspaceText = try arguments.requiredValue("--workspace")
        guard let workspace = WorkspaceID(validating: workspaceText) else {
            throw CommandLineError.invalidInput(
                "Invalid value \"\(workspaceText)\" for --workspace: expected the 16 hex digits printed by 'mac-run workspace-init'"
            )
        }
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
                throw CommandLineError.usage("Missing --kind for --action test; use package, unit, ui or all")
            }
            if kind == .package { try rejectPackageTestOptions(of: request) }
        }
        if request.workspaceFile != nil && request.project != nil {
            throw CommandLineError.invalidInput("--workspace-file and --project are mutually exclusive; pass only one")
        }
        if request.device != nil && request.platform != .iosSimulator {
            throw CommandLineError.invalidInput("--device only applies to --platform ios-sim; remove it for macos")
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
        let arguments = try ParsedArguments(tokens, spec: spec, subcommand: "job", positionalCount: 1)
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
        let arguments = try ParsedArguments(tokens, spec: OptionSpec(), subcommand: subcommand, positionalCount: 1)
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

struct OptionSpec {
    var valued: Set<String> = []
    var repeatable: Set<String> = []
    var flags: Set<String> = []
}

/// Options are `--name value` (the value is always the next token, even when it starts with `-`,
/// so that value validation can name it) or valueless flags.
struct ParsedArguments {
    private(set) var positional: [String] = []
    private var valuesByOption: [String: [String]] = [:]
    private var presentFlags: Set<String> = []

    init(_ tokens: ArraySlice<String>, spec: OptionSpec, subcommand: String, positionalCount: Int) throws {
        var remainingTokens = tokens[...]
        while let token = remainingTokens.popFirst() {
            guard token.hasPrefix("-") else {
                positional.append(token)
                continue
            }
            if spec.flags.contains(token) {
                guard presentFlags.insert(token).inserted else { throw Self.duplicate(token) }
            } else if spec.valued.contains(token) {
                guard let value = remainingTokens.popFirst() else {
                    throw CommandLineError.usage("Missing value for \(token); run 'mac-run \(subcommand) --help'")
                }
                let isRepeated = valuesByOption[token] != nil
                if isRepeated && !spec.repeatable.contains(token) { throw Self.duplicate(token) }
                valuesByOption[token, default: []].append(value)
            } else {
                throw CommandLineError.usage("Unknown option '\(token)' for \(subcommand); run 'mac-run \(subcommand) --help'")
            }
        }
        guard positional.count == positionalCount else {
            throw CommandLineError.usage(
                "mac-run \(subcommand) takes \(positionalCount) positional argument(s) but got \(positional.count); run 'mac-run \(subcommand) --help'"
            )
        }
    }

    func hasFlag(_ flag: String) -> Bool { presentFlags.contains(flag) }

    func value(_ option: String) -> String? { valuesByOption[option]?.first }

    func requiredValue(_ option: String) throws -> String {
        guard let value = value(option) else {
            throw CommandLineError.usage("Missing required option \(option)")
        }
        return value
    }

    func freeFormValue(_ option: String) throws -> String? {
        try value(option).map { try OptionValue.freeForm($0, option: option) }
    }

    func freeFormValues(_ option: String) throws -> [String] {
        try (valuesByOption[option] ?? []).map { try OptionValue.freeForm($0, option: option) }
    }

    func requiredAbsolutePath(_ option: String) throws -> String {
        try OptionValue.absolutePath(requiredValue(option), option: option)
    }

    func relativePath(_ option: String) throws -> String? {
        try value(option).map { try OptionValue.relativePath($0, option: option) }
    }

    func integer(_ option: String, in range: ClosedRange<Int>) throws -> Int? {
        try value(option).map { try OptionValue.integer($0, option: option, in: range) }
    }

    func enumCase<Case: RawRepresentable & CaseIterable>(_ type: Case.Type, _ option: String) throws -> Case?
    where Case.RawValue == String {
        try value(option).map { try OptionValue.enumCase(type, $0, option: option) }
    }

    func requiredEnumCase<Case: RawRepresentable & CaseIterable>(_ type: Case.Type, _ option: String) throws -> Case
    where Case.RawValue == String {
        try OptionValue.enumCase(type, requiredValue(option), option: option)
    }

    private static func duplicate(_ option: String) -> CommandLineError {
        .usage("Option \(option) was given more than once; pass it a single time")
    }
}

/// Validation of option values. Free-form values reach xcodebuild, swift, simctl or the disk, so each
/// must be unable to turn into an option or to smuggle in a second line.
enum OptionValue {
    static func freeForm(_ value: String, option: String) throws -> String {
        if value.isEmpty { throw invalid(value, option, "must not be empty") }
        if value.hasPrefix("-") { throw invalid(value, option, "must not start with \"-\"") }
        let controlScalars: Set<Unicode.Scalar> = ["\0", "\n", "\r"]
        if value.unicodeScalars.contains(where: controlScalars.contains) {
            throw invalid(value, option, "must not contain NUL or line break characters")
        }
        return value
    }

    static func absolutePath(_ value: String, option: String) throws -> String {
        let path = try freeForm(value, option: option)
        guard path.hasPrefix("/") else {
            throw invalid(value, option, "must be an absolute path starting with \"/\"")
        }
        return path
    }

    /// Syntax only; `SourcePathResolution.resolve` checks the path against the synced tree later.
    static func relativePath(_ value: String, option: String) throws -> String {
        let path = try freeForm(value, option: option)
        if path.hasPrefix("/") {
            throw invalid(value, option, "must be relative to the source directory, not absolute")
        }
        if path.split(separator: "/", omittingEmptySubsequences: false).contains("..") {
            throw invalid(value, option, "must not contain \"..\" components")
        }
        return path
    }

    static func integer(_ value: String, option: String, in range: ClosedRange<Int>) throws -> Int {
        guard let number = Int(value), range.contains(number) else {
            let upperBound = range.upperBound == Int.max ? "" : " to \(range.upperBound)"
            throw invalid(value, option, "must be a whole number from \(range.lowerBound)\(upperBound)")
        }
        return number
    }

    static func enumCase<Case: RawRepresentable & CaseIterable>(
        _ type: Case.Type, _ value: String, option: String
    ) throws -> Case where Case.RawValue == String {
        guard let enumCase = Case(rawValue: value) else {
            let allowedValues = Case.allCases.map(\.rawValue).joined(separator: ", ")
            throw invalid(value, option, "must be one of: \(allowedValues)")
        }
        return enumCase
    }

    private static func invalid(_ value: String, _ option: String, _ problem: String) -> CommandLineError {
        .invalidInput("Invalid value \(value.debugDescription) for \(option): \(problem)")
    }
}

enum Usage {
    static let bySubcommand: [String: String] = [
        "workspace-init": workspaceInit, "submit": submit, "job": job, "results": results,
        "cancel": cancel, "status": status, "sims-setup": simsSetup, "run-job": runJob,
        "session-start": sessionStart, "session": session, "session-end": sessionEnd, "run-session": runSession,
        "ui": ui,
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

        Each subcommand prints one JSON object on stdout. 'mac-run <subcommand> --help' shows its options.
        """

    static let workspaceInit = """
        usage: mac-run workspace-init --source-path <absolute path> [--branch <name>]
        """

    static let submit = """
        usage: mac-run submit --workspace <id> --action build|test --platform macos|ios-sim
                              [--kind package|unit|ui|all] [--subdir <relative path>]
                              [--workspace-file <relative path> | --project <relative path>]
                              [--scheme <name>] [--device <name>] [--only <Target[/Class[/method]]>]...
                              [--include-performance] [--client agent|ci] [--lock-wait-seconds 0..7200]

        --kind is required for --action test and not allowed for build. --kind package needs
        --platform macos and none of --workspace-file, --project, --scheme, --device, --only.
        --device needs --platform ios-sim. Default --client agent, default --lock-wait-seconds 1200.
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
