import Foundation

/// Pure translation of macui's argv into a validated `MacUICommand`. Nothing here touches the system.
public enum MacUICommandLine {
    static let coordinateRange = 0...10000
    static let amountRange = 1...20
    static let defaultAmount = 3
    static let maxDepthRange = 1...50
    public static let defaultMaxDepth = 50
    static let menuItemCountRange = 1...6
    static let windowSizeRange = 200...4000

    private static let targetOptions: Set<String> = ["--pid", "--bundle-id", "--app-path"]

    private static let optionSpecs: [String: OptionSpec] = [
        "permissions": OptionSpec(flags: ["--prompt"]),
        "launch": OptionSpec(valued: ["--app", "--home", "--output-log", "--arg"], repeatable: ["--arg"]),
        "terminate": bound(),
        "capture": bound(["--output"]),
        "tree": bound(["--max-depth"]),
        "press": bound(["--id", "--label"]),
        "click": bound(["--x", "--y"]),
        "type": bound(["--text-file"]),
        "key": bound(["--key", "--modifier"], repeatable: ["--modifier"]),
        "scroll": bound(["--direction", "--amount", "--x", "--y"]),
        "menu": bound(["--item"], repeatable: ["--item"]),
        "resize": bound(["--width", "--height"]),
    ]

    private static func bound(_ valued: Set<String> = [], repeatable: Set<String> = []) -> OptionSpec {
        OptionSpec(valued: targetOptions.union(valued), repeatable: repeatable)
    }

    public static func parse(_ arguments: [String]) throws -> MacUICommand {
        guard let name = arguments.first else {
            throw MacUIError.usage("No command given. Run 'macui --help' for the list.")
        }
        switch name {
        case "--help": return .help(Usage.text)
        case "--version": return .version
        default: break
        }
        guard let spec = optionSpecs[name] else {
            throw MacUIError.usage("Unknown command '\(name)'. Run 'macui --help' for the list.")
        }
        let options = try ParsedOptions(arguments.dropFirst(), spec: spec, command: name)

        switch name {
        case "permissions": return .permissions(prompt: options.hasFlag("--prompt"))
        case "launch": return .launch(try parseLaunch(options))
        default:
            let target = ExpectedTarget(
                pid: Int32(try options.requiredInteger("--pid", in: 2...Int(Int32.max))),
                bundleID: try options.requiredFreeForm("--bundle-id"),
                appPath: try options.requiredAppPath("--app-path")
            )
            return .targetBound(target, try parseAction(name, options))
        }
    }

    private static func parseLaunch(_ options: ParsedOptions) throws -> LaunchRequest {
        LaunchRequest(
            appPath: try options.requiredAppPath("--app"),
            homePath: try options.requiredAbsolutePath("--home"),
            outputLogPath: try options.requiredAbsolutePath("--output-log"),
            arguments: try options.values("--arg").map { try OptionValue.launchArgument($0, option: "--arg") }
        )
    }

    private static func parseAction(_ name: String, _ options: ParsedOptions) throws -> TargetAction {
        switch name {
        case "terminate": return .terminate
        case "capture": return .capture(outputPath: try options.requiredAbsolutePath("--output"))
        case "tree":
            return .tree(maxDepth: try options.integer("--max-depth", in: maxDepthRange) ?? defaultMaxDepth)
        case "press": return .press(try parseElementQuery(options))
        case "click":
            return .click(
                windowPoint: Point(
                    x: Double(try options.requiredInteger("--x", in: coordinateRange)),
                    y: Double(try options.requiredInteger("--y", in: coordinateRange))))
        case "type": return .type(textFilePath: try options.requiredAbsolutePath("--text-file"))
        case "key": return try parseKey(options)
        case "scroll": return try parseScroll(options)
        case "menu":
            let items = try options.freeFormValues("--item")
            guard menuItemCountRange.contains(items.count) else {
                throw MacUIError.invalidInput(
                    "menu needs \(menuItemCountRange.lowerBound) to \(menuItemCountRange.upperBound) --item values, got \(items.count)"
                )
            }
            return .menu(items: items)
        default:
            return .resize(
                width: try options.requiredInteger("--width", in: windowSizeRange),
                height: try options.requiredInteger("--height", in: windowSizeRange))
        }
    }

    private static func parseElementQuery(_ options: ParsedOptions) throws -> ElementQuery {
        switch (try options.freeForm("--id"), try options.freeForm("--label")) {
        case (let identifier?, nil): return .identifier(identifier)
        case (nil, let label?): return .label(label)
        default: throw MacUIError.usage("press needs exactly one of --id or --label")
        }
    }

    private static func parseKey(_ options: ParsedOptions) throws -> TargetAction {
        let keyName = try options.requiredValue("--key")
        guard let key = Key(name: keyName) else {
            throw MacUIError.invalidInput(
                "Invalid value \(keyName.debugDescription) for --key: must be one of: \(Key.allNames.joined(separator: ", "))"
            )
        }
        let modifiers = try options.values("--modifier").map {
            try OptionValue.enumCase(Modifier.self, $0, option: "--modifier")
        }
        return .key(key, modifiers: modifiers)
    }

    private static func parseScroll(_ options: ParsedOptions) throws -> TargetAction {
        let x = try options.integer("--x", in: coordinateRange)
        let y = try options.integer("--y", in: coordinateRange)
        let windowPoint: Point?
        switch (x, y) {
        case (let x?, let y?): windowPoint = Point(x: Double(x), y: Double(y))
        case (nil, nil): windowPoint = nil
        default: throw MacUIError.usage("scroll needs --x and --y together, or neither")
        }
        return .scroll(
            direction: try OptionValue.enumCase(
                ScrollDirection.self, try options.requiredValue("--direction"), option: "--direction"),
            amount: try options.integer("--amount", in: amountRange) ?? defaultAmount,
            windowPoint: windowPoint
        )
    }
}

struct OptionSpec {
    var valued: Set<String> = []
    var repeatable: Set<String> = []
    var flags: Set<String> = []
}

/// Options are `--name value` (the value is always the next token, even when it starts with `-`,
/// so that value validation can name it) or valueless flags.
struct ParsedOptions {
    private var valuesByOption: [String: [String]] = [:]
    private var presentFlags: Set<String> = []

    init(_ tokens: ArraySlice<String>, spec: OptionSpec, command: String) throws {
        var remainingTokens = tokens[...]
        while let token = remainingTokens.popFirst() {
            if spec.flags.contains(token) {
                guard presentFlags.insert(token).inserted else { throw Self.duplicate(token) }
            } else if spec.valued.contains(token) {
                guard let value = remainingTokens.popFirst() else {
                    throw MacUIError.usage("Missing value for \(token); run 'macui --help'")
                }
                if valuesByOption[token] != nil && !spec.repeatable.contains(token) { throw Self.duplicate(token) }
                valuesByOption[token, default: []].append(value)
            } else {
                throw MacUIError.usage("Unknown option or argument '\(token)' for \(command); run 'macui --help'")
            }
        }
    }

    func hasFlag(_ flag: String) -> Bool { presentFlags.contains(flag) }

    func values(_ option: String) -> [String] { valuesByOption[option] ?? [] }

    func requiredValue(_ option: String) throws -> String {
        guard let value = valuesByOption[option]?.first else {
            throw MacUIError.usage("Missing required option \(option)")
        }
        return value
    }

    func freeForm(_ option: String) throws -> String? {
        try valuesByOption[option]?.first.map { try OptionValue.freeForm($0, option: option) }
    }

    func freeFormValues(_ option: String) throws -> [String] {
        try values(option).map { try OptionValue.freeForm($0, option: option) }
    }

    func requiredFreeForm(_ option: String) throws -> String {
        try OptionValue.freeForm(requiredValue(option), option: option)
    }

    func requiredAbsolutePath(_ option: String) throws -> String {
        try OptionValue.absolutePath(requiredValue(option), option: option)
    }

    func requiredAppPath(_ option: String) throws -> String {
        try OptionValue.appPath(requiredValue(option), option: option)
    }

    func integer(_ option: String, in range: ClosedRange<Int>) throws -> Int? {
        try valuesByOption[option]?.first.map { try OptionValue.integer($0, option: option, in: range) }
    }

    func requiredInteger(_ option: String, in range: ClosedRange<Int>) throws -> Int {
        try OptionValue.integer(requiredValue(option), option: option, in: range)
    }

    private static func duplicate(_ option: String) -> MacUIError {
        .usage("Option \(option) was given more than once; pass it a single time")
    }
}

/// Validation of option values: free-form values must be unable to turn into an option or to smuggle in a second line.
enum OptionValue {
    static func freeForm(_ value: String, option: String) throws -> String {
        if value.isEmpty { throw invalid(value, option, "must not be empty") }
        if value.hasPrefix("-") { throw invalid(value, option, "must not start with \"-\"") }
        try rejectControlCharacters(value, option: option)
        return value
    }

    /// Arguments for the app under test come after `open --args`, so a leading "-" (such as
    /// `-AppleInterfaceStyle`) cannot be read by macui or `open` as an option of their own.
    static func launchArgument(_ value: String, option: String) throws -> String {
        if value.isEmpty { throw invalid(value, option, "must not be empty") }
        try rejectControlCharacters(value, option: option)
        return value
    }

    static func absolutePath(_ value: String, option: String) throws -> String {
        let path = try freeForm(value, option: option)
        guard path.hasPrefix("/") else {
            throw invalid(value, option, "must be an absolute path starting with \"/\"")
        }
        return path
    }

    static func appPath(_ value: String, option: String) throws -> String {
        let path = try absolutePath(value, option: option)
        guard path.hasSuffix(".app") else {
            throw invalid(value, option, "must be the path of a .app bundle")
        }
        return path
    }

    static func integer(_ value: String, option: String, in range: ClosedRange<Int>) throws -> Int {
        guard let number = Int(value), range.contains(number) else {
            throw invalid(value, option, "must be a whole number from \(range.lowerBound) to \(range.upperBound)")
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

    private static func rejectControlCharacters(_ value: String, option: String) throws {
        let controlScalars: Set<Unicode.Scalar> = ["\0", "\n", "\r"]
        if value.unicodeScalars.contains(where: controlScalars.contains) {
            throw invalid(value, option, "must not contain NUL or line break characters")
        }
    }

    private static func invalid(_ value: String, _ option: String, _ problem: String) -> MacUIError {
        .invalidInput("Invalid value \(value.debugDescription) for \(option): \(problem)")
    }
}

enum Usage {
    static let text = """
        usage: macui <command> [options]

        Commands:
          --version                    print {"version": "..."}
          permissions [--prompt]       print the Accessibility and Screen Recording state
          launch --app <path.app> --home <dir> --output-log <file> [--arg A]...
          terminate | capture --output <png> | tree [--max-depth 1..50] | press (--id I | --label L)
          click --x N --y N | type --text-file <file> | key --key K [--modifier M]...
          scroll --direction up|down|left|right [--amount 1..20] [--x N --y N]
          menu --item A [--item B]... | resize --width 200..4000 --height 200..4000

        Every command except launch, permissions and --version also needs
        --pid <pid> --bundle-id <id> --app-path <path.app> and refuses anything outside that app (exit 77).
        Exit codes: 0 ok, 64 usage, 65 invalid input or element not found, 69 permission missing, 70 internal, 77 refused.
        """
}
