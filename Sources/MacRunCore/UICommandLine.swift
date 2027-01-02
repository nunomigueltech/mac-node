import Foundation
import UICore
import XCDriverCore

/// The `--service` values of `ui grant`; they are `simctl privacy` service names.
enum PrivacyService: String, CaseIterable, Equatable {
    case all, calendar, contacts, location, photos, microphone, motion, reminders, siri
    case contactsLimited = "contacts-limited"
    case locationAlways = "location-always"
    case photosAdd = "photos-add"
    case mediaLibrary = "media-library"
}

/// The `--action` values of `ui device`; they are `axe button` names.
enum DeviceButton: String, CaseIterable, Equatable {
    case home, lock, siri
}

/// A pixel of the latest screenshot.
struct PixelPoint: Equatable {
    let x: Int
    let y: Int
}

enum UITarget: Equatable {
    case element(ElementQuery)
    case pixel(PixelPoint)
}

enum SwipeMotion: Equatable {
    /// The direction the finger moves.
    case direction(ScrollDirection)
    case between(from: PixelPoint, to: PixelPoint)
}

/// One validated `ui` action with everything it needs.
enum UIOperation: Equatable {
    case launch(arguments: [String], isKeyboardNavigationOn: Bool? = nil)
    case terminate
    case reset
    case screenshot
    case tree(maxDepth: Int?)
    case logs(maxBytes: Int)
    case tap(UITarget, button: MouseButton = .left, count: Int = 1, modifiers: [Modifier] = [])
    case hover(UITarget)
    /// An empty path asks for the open menu, or the menu bar's titles when none is open.
    case menuList(path: [String])
    /// Apple's accessibility audit of a hidden copy.
    case audit
    case type(text: String)
    case key(Key, modifiers: [Modifier])
    case drag(from: UITarget, to: UITarget, modifiers: [Modifier], holdSeconds: Double)
    case scroll(ScrollDirection, amount: Int, at: PixelPoint?)
    case swipe(SwipeMotion)
    case waitFor(ElementQuery, timeoutSeconds: Int, toBeGone: Bool)
    case menuSelect(items: [String])
    case windowResize(width: Int, height: Int)
    case openURL(String)
    case setLocation(latitude: Double, longitude: Double)
    case push(payload: String)
    case grant(PrivacyService)
    case device(DeviceButton)
    case appearance(AppearanceMode)

    /// Whether the app of a session on `target` can do this; the other actions work on one platform only.
    func isSupported(on target: SessionTarget) -> Bool {
        if target == .live {
            return switch self {
            case .launch, .terminate, .screenshot, .tree, .logs, .tap, .type, .key, .waitFor, .menuSelect, .windowResize,
                .hover, .menuList, .audit, .scroll, .drag, .appearance:
                true
            default: false
            }
        }
        return switch self {
        case .hover, .menuList, .audit: false
        case .tap(_, let button, let count, let modifiers): button == .left && count == 1 && modifiers.isEmpty
        case .menuSelect, .windowResize, .drag: target == .mac
        case .swipe, .openURL, .setLocation, .push, .grant, .device, .appearance: target == .ios
        default: true
        }
    }

    /// Tree and logs read state; every other action ends with a screenshot of the result.
    var capturesScreenshot: Bool {
        switch self {
        case .tree, .logs, .menuList, .audit: false
        default: true
        }
    }
}

struct UIRequest: Equatable {
    let sessionID: SessionID
    let action: UIAction
    let operation: UIOperation
}

/// The action names of `mac-run ui` with the options each one takes besides `--session`.
enum UIAction: String, CaseIterable {
    case launch, terminate, reset, screenshot, tree, logs, tap, type, key, drag, scroll, swipe
    case waitFor = "wait-for"
    case hover
    case menuList = "menu-list"
    case menuSelect = "menu-select"
    case windowResize = "window-resize"
    case openURL = "open-url"
    case setLocation = "set-location"
    case push, grant, device, appearance, audit

    var optionSpec: OptionSpec {
        switch self {
        case .launch: OptionSpec(valued: ["--arg", "--keyboard-navigation"], repeatable: ["--arg"])
        case .terminate, .reset, .screenshot, .audit: OptionSpec()
        case .tree: OptionSpec(valued: ["--max-depth"])
        case .logs: OptionSpec(valued: ["--max-bytes"])
        case .tap:
            OptionSpec(
                valued: ["--id", "--label", "--x", "--y", "--button", "--count", "--modifier"], repeatable: ["--modifier"])
        case .hover: OptionSpec(valued: ["--id", "--label", "--x", "--y"])
        case .menuList: OptionSpec(valued: ["--item"], repeatable: ["--item"])
        case .type: OptionSpec(valued: ["--text"])
        case .key: OptionSpec(valued: ["--key", "--modifier"], repeatable: ["--modifier"])
        case .drag:
            OptionSpec(
                valued: [
                    "--from-id", "--from-label", "--from-x", "--from-y", "--to-id", "--to-label", "--to-x", "--to-y",
                    "--modifier", "--hold-seconds",
                ], repeatable: ["--modifier"])
        case .scroll: OptionSpec(valued: ["--direction", "--amount", "--x", "--y"])
        case .swipe: OptionSpec(valued: ["--direction", "--from-x", "--from-y", "--to-x", "--to-y"])
        case .waitFor: OptionSpec(valued: ["--id", "--label", "--timeout-seconds"], flags: ["--gone"])
        case .menuSelect: OptionSpec(valued: ["--item"], repeatable: ["--item"])
        case .windowResize: OptionSpec(valued: ["--width", "--height"])
        case .openURL: OptionSpec(valued: ["--url"])
        case .setLocation: OptionSpec(valued: ["--latitude", "--longitude"])
        case .push: OptionSpec(valued: ["--payload"])
        case .grant: OptionSpec(valued: ["--service"])
        case .device: OptionSpec(valued: ["--action"])
        case .appearance: OptionSpec(valued: ["--mode"])
        }
    }
}

extension CommandParser {
    static let uiLogsMaxBytesRange = 1...262_144
    static let clickCountRange = 1...2
    static let waitTimeoutSecondsRange = 1...30
    static let defaultWaitTimeoutSeconds = 10
    static let maxURLLength = 2048
    static let maxPayloadBytes = 4096

    static func parseUI(_ tokens: ArraySlice<String>) throws -> Command {
        guard let actionText = tokens.first, !actionText.hasPrefix("-") else {
            throw CommandLineError.usage("Missing action for ui; run 'mac-run ui --help'")
        }
        guard let action = UIAction(rawValue: actionText) else {
            let actions = UIAction.allCases.map(\.rawValue).joined(separator: ", ")
            throw CommandLineError.usage("Unknown ui action '\(actionText)'; use one of: \(actions)")
        }
        var spec = action.optionSpec
        spec.valued.insert("--session")
        let arguments = try ParsedOptions(tokens.dropFirst(), spec: spec, subcommand: "ui", positionalCount: 0)
        let sessionID = try parseSessionID(try arguments.requiredValue("--session"))
        return .ui(UIRequest(sessionID: sessionID, action: action, operation: try parseOperation(action, arguments)))
    }

    private static func parseOperation(_ action: UIAction, _ arguments: ParsedOptions) throws -> UIOperation {
        switch action {
        case .launch:
            return .launch(
                arguments: try parseLaunchArguments(arguments),
                isKeyboardNavigationOn: try parseKeyboardNavigation(arguments))
        case .terminate: return .terminate
        case .reset: return .reset
        case .screenshot: return .screenshot
        case .audit: return .audit
        case .tree: return .tree(maxDepth: try arguments.integer("--max-depth", in: UIRules.treeDepthRange))
        case .logs:
            return .logs(
                maxBytes: try arguments.integer("--max-bytes", in: uiLogsMaxBytesRange) ?? defaultMaxLogBytes)
        case .tap: return try parseTap(arguments)
        case .hover: return .hover(try parseRequiredTarget(arguments))
        case .menuList:
            let path = try arguments.freeFormValues("--item")
            guard path.count <= UIRules.menuItemCountRange.upperBound else {
                throw CommandLineError.usage(UIRules.menuItemCountMessage(command: "menu-list", count: path.count))
            }
            return .menuList(path: path)
        case .type: return .type(text: try parseText(arguments))
        case .key: return try parseKey(arguments)
        case .drag: return try parseDrag(arguments)
        case .scroll: return try parseScroll(arguments)
        case .swipe: return .swipe(try parseSwipeMotion(arguments))
        case .waitFor: return try parseWaitFor(arguments)
        case .menuSelect:
            let items = try arguments.freeFormValues("--item")
            guard UIRules.menuItemCountRange.contains(items.count) else {
                throw CommandLineError.usage(UIRules.menuItemCountMessage(command: "menu-select", count: items.count))
            }
            return .menuSelect(items: items)
        case .windowResize:
            return .windowResize(
                width: try requiredInteger(arguments, "--width", in: UIRules.windowSizeRange),
                height: try requiredInteger(arguments, "--height", in: UIRules.windowSizeRange))
        case .openURL: return .openURL(try parseURL(arguments))
        case .setLocation:
            return .setLocation(
                latitude: try requiredNumber(arguments, "--latitude", in: -90...90),
                longitude: try requiredNumber(arguments, "--longitude", in: -180...180))
        case .push: return .push(payload: try parsePayload(arguments))
        case .grant: return .grant(try arguments.requiredEnumCase(PrivacyService.self, "--service"))
        case .device: return .device(try arguments.requiredEnumCase(DeviceButton.self, "--action"))
        case .appearance: return .appearance(try arguments.requiredEnumCase(AppearanceMode.self, "--mode"))
        }
    }

    static func parseKeyboardNavigation(_ arguments: ParsedOptions) throws -> Bool? {
        guard let text = try arguments.value("--keyboard-navigation") else { return nil }
        guard let isOn = Bool(text) else {
            throw CommandLineError.invalidInput(
                "Invalid value \(text.debugDescription) for --keyboard-navigation: use true or false")
        }
        return isOn
    }

    // MARK: Targets

    /// A target given by `--<prefix>id`, `--<prefix>label` or `--<prefix>x` with `--<prefix>y`; `role` names it in messages.
    private static func parseRequiredTarget(
        _ arguments: ParsedOptions, prefix: String = "", role: String = "target"
    ) throws -> UITarget {
        let element = try parseElementQuery(arguments, prefix: prefix)
        let pixel = try parsePixel(arguments, xOption: "--\(prefix)x", yOption: "--\(prefix)y")
        let choices = "--\(prefix)id, --\(prefix)label or --\(prefix)x with --\(prefix)y"
        switch (element, pixel) {
        case (let query?, nil): return .element(query)
        case (nil, let point?): return .pixel(point)
        case (nil, nil): throw CommandLineError.usage("Missing \(role): pass \(choices)")
        default: throw CommandLineError.usage("Pass exactly one \(role): \(choices)")
        }
    }

    private static func parseElementQuery(_ arguments: ParsedOptions, prefix: String = "") throws -> ElementQuery? {
        let idOption = "--\(prefix)id"
        let labelOption = "--\(prefix)label"
        switch (try arguments.freeFormValue(idOption), try arguments.freeFormValue(labelOption)) {
        case (let identifier?, nil): return .identifier(identifier)
        case (nil, let label?): return .label(label)
        case (nil, nil): return nil
        default: throw CommandLineError.usage("Pass exactly one of \(idOption) or \(labelOption)")
        }
    }

    private static func parsePixel(
        _ arguments: ParsedOptions, xOption: String, yOption: String
    ) throws -> PixelPoint? {
        switch (try arguments.integer(xOption, in: UIRules.coordinateRange), try arguments.integer(yOption, in: UIRules.coordinateRange)) {
        case (let x?, let y?): return PixelPoint(x: x, y: y)
        case (nil, nil): return nil
        default: throw CommandLineError.usage("\(xOption) and \(yOption) go together; pass both or neither")
        }
    }

    // MARK: Actions with several options

    private static func parseTap(_ arguments: ParsedOptions) throws -> UIOperation {
        let button = try arguments.enumCase(MouseButton.self, "--button") ?? .left
        let modifiers = try parseModifiers(arguments)
        guard button == .left || modifiers.isEmpty else {
            throw CommandLineError.usage("--modifier goes with a left click only")
        }
        return .tap(
            try parseRequiredTarget(arguments), button: button,
            count: try arguments.integer("--count", in: clickCountRange) ?? 1, modifiers: modifiers)
    }

    private static func parseKey(_ arguments: ParsedOptions) throws -> UIOperation {
        let key = try UIRules.parseKey(arguments.requiredValue("--key"))
        return .key(key, modifiers: try parseModifiers(arguments))
    }

    private static func parseModifiers(_ arguments: ParsedOptions) throws -> [Modifier] {
        try arguments.freeFormValues("--modifier").map {
            try OptionValue.enumCase(Modifier.self, $0, option: "--modifier")
        }
    }

    private static func parseDrag(_ arguments: ParsedOptions) throws -> UIOperation {
        .drag(
            from: try parseRequiredTarget(arguments, prefix: "from-", role: "source"),
            to: try parseRequiredTarget(arguments, prefix: "to-"),
            modifiers: try parseModifiers(arguments),
            holdSeconds: try arguments.value("--hold-seconds").map {
                try parseNumber($0, "--hold-seconds", in: DriverDrag.holdSecondsRange)
            } ?? DriverDrag.defaultHoldSeconds)
    }

    private static func parseScroll(_ arguments: ParsedOptions) throws -> UIOperation {
        let point = try parsePixel(arguments, xOption: "--x", yOption: "--y")
        return .scroll(
            try arguments.requiredEnumCase(ScrollDirection.self, "--direction"),
            amount: try arguments.integer("--amount", in: UIRules.scrollAmountRange) ?? UIRules.defaultScrollAmount,
            at: point)
    }

    private static func parseSwipeMotion(_ arguments: ParsedOptions) throws -> SwipeMotion {
        let direction = try arguments.enumCase(ScrollDirection.self, "--direction")
        let from = try parsePixel(arguments, xOption: "--from-x", yOption: "--from-y")
        let to = try parsePixel(arguments, xOption: "--to-x", yOption: "--to-y")
        switch (direction, from, to) {
        case (let direction?, nil, nil): return .direction(direction)
        case (nil, let from?, let to?): return .between(from: from, to: to)
        default:
            throw CommandLineError.usage("swipe needs --direction, or --from-x --from-y --to-x --to-y; not both")
        }
    }

    private static func parseWaitFor(_ arguments: ParsedOptions) throws -> UIOperation {
        guard let query = try parseElementQuery(arguments) else {
            throw CommandLineError.usage("Missing target: pass --id or --label")
        }
        return .waitFor(
            query,
            timeoutSeconds: try arguments.integer("--timeout-seconds", in: waitTimeoutSecondsRange)
                ?? defaultWaitTimeoutSeconds,
            toBeGone: arguments.hasFlag("--gone"))
    }

    // MARK: Values

    /// Unlike the other free-form values, a launch argument may start with "-" (`--fixture=plan`): the app reads
    /// it after `open --args` or `simctl launch <udid> <bundle id>`, and `macui launch --arg` takes the next token
    /// as its value, so no tool reads it as an option.
    private static func parseLaunchArguments(_ arguments: ParsedOptions) throws -> [String] {
        try arguments.values("--arg").map { try OptionValue.freeForm($0, option: "--arg", allowingLeadingDash: true) }
    }

    /// Unlike the free-form values, the text may start with "-": it travels in a file, never as an argument.
    private static func parseText(_ arguments: ParsedOptions) throws -> String {
        let text = try arguments.requiredValue("--text")
        if text.isEmpty { throw invalidValue(text, "--text", "must not be empty") }
        let forbiddenScalars: Set<Unicode.Scalar> = ["\0", "\n", "\r"]
        if text.unicodeScalars.contains(where: forbiddenScalars.contains) {
            throw invalidValue(
                text, "--text", "must not contain NUL or line breaks (press return with the key action instead)")
        }
        return text
    }

    private static func parseURL(_ arguments: ParsedOptions) throws -> String {
        let text = try OptionValue.freeForm(try arguments.requiredValue("--url"), option: "--url")
        if text.count > maxURLLength {
            throw invalidValue(text, "--url", "must be at most \(maxURLLength) characters")
        }
        guard let scheme = URL(string: text)?.scheme, !scheme.isEmpty else {
            throw invalidValue(text, "--url", "must be a URL with a scheme such as https://")
        }
        return text
    }

    private static func parsePayload(_ arguments: ParsedOptions) throws -> String {
        let text = try arguments.requiredValue("--payload")
        if text.utf8.count > maxPayloadBytes {
            throw invalidValue(text, "--payload", "must be at most \(maxPayloadBytes) bytes")
        }
        let parsed = try? JSONSerialization.jsonObject(with: Data(text.utf8))
        guard parsed is [String: Any] else { throw invalidValue(text, "--payload", "must be a JSON object") }
        return text
    }

    private static func requiredInteger(
        _ arguments: ParsedOptions, _ option: String, in range: ClosedRange<Int>
    ) throws -> Int {
        guard let number = try arguments.integer(option, in: range) else {
            throw CommandLineError.usage("Missing required option \(option)")
        }
        return number
    }

    private static func requiredNumber(
        _ arguments: ParsedOptions, _ option: String, in range: ClosedRange<Double>
    ) throws -> Double {
        try parseNumber(try arguments.requiredValue(option), option, in: range)
    }

    private static func parseNumber(_ text: String, _ option: String, in range: ClosedRange<Double>) throws -> Double {
        guard let number = Double(text), number.isFinite, range.contains(number) else {
            throw invalidValue(text, option, "must be a number from \(range.lowerBound) to \(range.upperBound)")
        }
        return number
    }

    private static func invalidValue(_ value: String, _ option: String, _ problem: String) -> CommandLineError {
        CommandLineError(OptionError.invalidValue(String(value.prefix(80)), option, problem))
    }
}

extension Usage {
    static let ui = """
        usage: mac-run ui <action> --session <id> [options]

        Actions and their options (every action takes --session):
          launch [--arg A]...            restart the app with these launch arguments (live: --name or --name=value only)
          terminate | reset | screenshot
          tree [--max-depth 1..50]       the accessibility tree; no screenshot
          logs [--max-bytes 1..262144]   what the app wrote to stdout and stderr since the last call (default 65536)
          tap (--id I | --label L | --x N --y N) [--button left|right] [--count 1|2] [--modifier M]...
                                         right, 2 and --modifier (left only): live only
          hover (--id I | --label L | --x N --y N)   live only; the pointer stays there
          menu-list [--item A]...        live only; a menu's items, else the open menu's, else the bar's titles; no screenshot
          audit                          live only; Apple's accessibility audit: its findings and what it could not check
          type --text T                  no line breaks; press return with key
          key --key K [--modifier M]...  M is cmd, shift, option or control
          drag (--from-id I | --from-label L | --from-x N --from-y N) (--to-id I | --to-label L | --to-x N --to-y N)
               [--modifier M]... [--hold-seconds 0..5]   macOS only; starts a real drag (default hold 0.5 s)
          scroll --direction up|down|left|right [--amount 1..20] [--x N --y N]
          swipe (--direction D | --from-x N --from-y N --to-x N --to-y N)   iOS only
          wait-for (--id I | --label L) [--timeout-seconds 1..30] [--gone]
          menu-select --item A [--item B]...  (1 to 6 items)   macOS only
          window-resize --width 200..4000 --height 200..4000   macOS only
          open-url --url U | set-location --latitude -90..90 --longitude -180..180   iOS only
          push --payload <JSON object, at most 4096 bytes> | grant --service S | device --action home|lock|siri   iOS only
          appearance --mode light|dark   iOS and live only

        Values of --id, --label, --url and --item must not be empty, start with "-" or contain line breaks.
        Values of --arg may start with "-" but must not be empty or contain line breaks.
        Coordinates are pixels of the latest screenshot (0..10000). --service is one of: \
        \(PrivacyService.allCases.map(\.rawValue).joined(separator: ", ")).
        Prints one JSON object with session_id, action, the action's result and, except for tree, logs, menu-list and audit,
        a JPEG screenshot as base64 under "screenshot". logs shows only what the app launched by the session
        writes to stdout and stderr (including os_log messages), not system logs or crash reports.
        """
}
