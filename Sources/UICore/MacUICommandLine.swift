import Foundation

/// Pure translation of macui's argv into a validated `MacUICommand`. Nothing here touches the system.
public enum MacUICommandLine {
    public static let defaultMaxDepth = 50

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
        do {
            return try parseValidated(arguments)
        } catch let error as OptionError {
            throw MacUIError(error)
        }
    }

    private static func parseValidated(_ arguments: [String]) throws -> MacUICommand {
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
        let options = try ParsedOptions(arguments.dropFirst(), spec: spec, command: name, invocation: "macui")

        switch name {
        case "permissions": return .permissions(prompt: options.hasFlag("--prompt"))
        case "launch": return .launch(try parseLaunch(options))
        default:
            let target = ExpectedTarget(
                pid: Int32(try options.requiredInteger("--pid", in: 2...Int(Int32.max))),
                bundleID: try options.requiredFreeFormValue("--bundle-id"),
                appPath: try requiredAppPath(options, "--app-path")
            )
            return .targetBound(target, try parseAction(name, options))
        }
    }

    private static func parseLaunch(_ options: ParsedOptions) throws -> LaunchRequest {
        LaunchRequest(
            appPath: try requiredAppPath(options, "--app"),
            homePath: try options.requiredAbsolutePath("--home"),
            outputLogPath: try options.requiredAbsolutePath("--output-log"),
            arguments: try options.values("--arg").map { try OptionValue.freeForm($0, option: "--arg", allowingLeadingDash: true) }
        )
    }

    private static func parseAction(_ name: String, _ options: ParsedOptions) throws -> TargetAction {
        switch name {
        case "terminate": return .terminate
        case "capture": return .capture(outputPath: try options.requiredAbsolutePath("--output"))
        case "tree":
            return .tree(maxDepth: try options.integer("--max-depth", in: UIRules.treeDepthRange) ?? defaultMaxDepth)
        case "press": return .press(try parseElementQuery(options))
        case "click":
            return .click(
                windowPoint: Point(
                    x: Double(try options.requiredInteger("--x", in: UIRules.coordinateRange)),
                    y: Double(try options.requiredInteger("--y", in: UIRules.coordinateRange))))
        case "type": return .type(textFilePath: try options.requiredAbsolutePath("--text-file"))
        case "key": return try parseKey(options)
        case "scroll": return try parseScroll(options)
        case "menu":
            let items = try options.freeFormValues("--item")
            guard UIRules.menuItemCountRange.contains(items.count) else {
                throw MacUIError.invalidInput(UIRules.menuItemCountMessage(command: "menu", count: items.count))
            }
            return .menu(items: items)
        default:
            return .resize(
                width: try options.requiredInteger("--width", in: UIRules.windowSizeRange),
                height: try options.requiredInteger("--height", in: UIRules.windowSizeRange))
        }
    }

    private static func parseElementQuery(_ options: ParsedOptions) throws -> ElementQuery {
        let message = "press needs exactly one of --id or --label"
        guard let query = try options.elementQuery(bothGivenMessage: message) else { throw OptionError.usage(message) }
        return query
    }

    private static func requiredAppPath(_ options: ParsedOptions, _ option: String) throws -> String {
        let value = try options.requiredValue(option)
        let path = try OptionValue.absolutePath(value, option: option)
        guard path.hasSuffix(".app") else {
            throw OptionError.invalidValue(value, option, "must be the path of a .app bundle")
        }
        return path
    }

    private static func parseKey(_ options: ParsedOptions) throws -> TargetAction {
        let key = try UIRules.parseKey(options.requiredValue("--key"))
        let modifiers = try options.values("--modifier").map {
            try OptionValue.enumCase(Modifier.self, $0, option: "--modifier")
        }
        return .key(key, modifiers: modifiers)
    }

    private static func parseScroll(_ options: ParsedOptions) throws -> TargetAction {
        let x = try options.integer("--x", in: UIRules.coordinateRange)
        let y = try options.integer("--y", in: UIRules.coordinateRange)
        let windowPoint: Point?
        switch (x, y) {
        case (let x?, let y?): windowPoint = Point(x: Double(x), y: Double(y))
        case (nil, nil): windowPoint = nil
        default: throw OptionError.usage("scroll needs --x and --y together, or neither")
        }
        return .scroll(
            direction: try OptionValue.enumCase(
                ScrollDirection.self, try options.requiredValue("--direction"), option: "--direction"),
            amount: try options.integer("--amount", in: UIRules.scrollAmountRange) ?? UIRules.defaultScrollAmount,
            windowPoint: windowPoint
        )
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
