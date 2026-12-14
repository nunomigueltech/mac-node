import Foundation

/// A command line the user got wrong: `usage` for its shape (exit 64), `invalidInput` for a value (exit 65).
/// `MacUIError` and mac-run's `CommandLineError` each turn it into their own error.
public enum OptionError: Error, Equatable {
    case usage(String)
    case invalidInput(String)

    public static func invalidValue(_ value: String, _ option: String, _ problem: String) -> OptionError {
        .invalidInput("Invalid value \(value.debugDescription) for \(option): \(problem)")
    }
}

public struct OptionSpec: Sendable {
    public var valued: Set<String>
    public var repeatable: Set<String>
    public var flags: Set<String>

    public init(valued: Set<String> = [], repeatable: Set<String> = [], flags: Set<String> = []) {
        self.valued = valued
        self.repeatable = repeatable
        self.flags = flags
    }
}

/// Options are `--name value` (the value is always the next token, even when it starts with `-`,
/// so that value validation can name it) or valueless flags.
public struct ParsedOptions {
    public private(set) var positional: [String] = []
    private var valuesByOption: [String: [String]] = [:]
    private var presentFlags: Set<String> = []

    /// `command` names the command in messages and `invocation` is what the user types to reach its help
    /// (`mac-run ui`, `macui`). With a `positionalCount` the tokens that do not start with `-` are positional
    /// arguments; without one they are unknown arguments.
    public init(
        _ tokens: ArraySlice<String>, spec: OptionSpec, command: String, invocation: String, positionalCount: Int? = nil
    ) throws {
        var remainingTokens = tokens[...]
        while let token = remainingTokens.popFirst() {
            if positionalCount != nil && !token.hasPrefix("-") {
                positional.append(token)
            } else if spec.flags.contains(token) {
                guard presentFlags.insert(token).inserted else { throw Self.duplicate(token) }
            } else if spec.valued.contains(token) {
                guard let value = remainingTokens.popFirst() else {
                    throw OptionError.usage("Missing value for \(token); run '\(invocation) --help'")
                }
                let isRepeated = valuesByOption[token] != nil
                if isRepeated && !spec.repeatable.contains(token) { throw Self.duplicate(token) }
                valuesByOption[token, default: []].append(value)
            } else {
                let unknown = positionalCount == nil ? "Unknown option or argument" : "Unknown option"
                throw OptionError.usage("\(unknown) '\(token)' for \(command); run '\(invocation) --help'")
            }
        }
        if let positionalCount, positional.count != positionalCount {
            throw OptionError.usage(
                "\(invocation) takes \(positionalCount) positional argument(s) but got \(positional.count); run '\(invocation) --help'"
            )
        }
    }

    public func hasFlag(_ flag: String) -> Bool { presentFlags.contains(flag) }

    public func value(_ option: String) -> String? { valuesByOption[option]?.first }

    public func values(_ option: String) -> [String] { valuesByOption[option] ?? [] }

    public func requiredValue(_ option: String) throws -> String {
        guard let value = value(option) else {
            throw OptionError.usage("Missing required option \(option)")
        }
        return value
    }

    public func freeFormValue(_ option: String) throws -> String? {
        try value(option).map { try OptionValue.freeForm($0, option: option) }
    }

    public func freeFormValues(_ option: String) throws -> [String] {
        try values(option).map { try OptionValue.freeForm($0, option: option) }
    }

    public func requiredFreeFormValue(_ option: String) throws -> String {
        try OptionValue.freeForm(requiredValue(option), option: option)
    }

    public func requiredAbsolutePath(_ option: String) throws -> String {
        try OptionValue.absolutePath(requiredValue(option), option: option)
    }

    public func relativePath(_ option: String) throws -> String? {
        try value(option).map { try OptionValue.relativePath($0, option: option) }
    }

    public func integer(_ option: String, in range: ClosedRange<Int>) throws -> Int? {
        try value(option).map { try OptionValue.integer($0, option: option, in: range) }
    }

    public func requiredInteger(_ option: String, in range: ClosedRange<Int>) throws -> Int {
        try OptionValue.integer(requiredValue(option), option: option, in: range)
    }

    public func enumCase<Case: RawRepresentable & CaseIterable>(_ type: Case.Type, _ option: String) throws -> Case?
    where Case.RawValue == String {
        try value(option).map { try OptionValue.enumCase(type, $0, option: option) }
    }

    public func requiredEnumCase<Case: RawRepresentable & CaseIterable>(_ type: Case.Type, _ option: String) throws
        -> Case
    where Case.RawValue == String {
        try OptionValue.enumCase(type, requiredValue(option), option: option)
    }

    private static func duplicate(_ option: String) -> OptionError {
        .usage("Option \(option) was given more than once; pass it a single time")
    }
}

/// Validation of option values. Free-form values reach xcodebuild, swift, simctl, the disk or an app, so each
/// must be unable to turn into an option or to smuggle in a second line.
public enum OptionValue {
    /// `allowingLeadingDash` is for arguments that come after `open --args`, where a leading "-"
    /// (such as `-AppleInterfaceStyle`) cannot be read as an option of macui or `open`.
    public static func freeForm(_ value: String, option: String, allowingLeadingDash: Bool = false) throws -> String {
        if value.isEmpty { throw OptionError.invalidValue(value, option, "must not be empty") }
        if value.hasPrefix("-") && !allowingLeadingDash {
            throw OptionError.invalidValue(value, option, "must not start with \"-\"")
        }
        let controlScalars: Set<Unicode.Scalar> = ["\0", "\n", "\r"]
        if value.unicodeScalars.contains(where: controlScalars.contains) {
            throw OptionError.invalidValue(value, option, "must not contain NUL or line break characters")
        }
        return value
    }

    public static func absolutePath(_ value: String, option: String) throws -> String {
        let path = try freeForm(value, option: option)
        guard path.hasPrefix("/") else {
            throw OptionError.invalidValue(value, option, "must be an absolute path starting with \"/\"")
        }
        return path
    }

    /// Syntax only; the caller checks the path against the files it means later.
    public static func relativePath(_ value: String, option: String) throws -> String {
        let path = try freeForm(value, option: option)
        if path.hasPrefix("/") {
            throw OptionError.invalidValue(value, option, "must be relative to the source directory, not absolute")
        }
        if path.split(separator: "/", omittingEmptySubsequences: false).contains("..") {
            throw OptionError.invalidValue(value, option, "must not contain \"..\" components")
        }
        return path
    }

    public static func integer(_ value: String, option: String, in range: ClosedRange<Int>) throws -> Int {
        guard let number = Int(value), range.contains(number) else {
            let upperBound = range.upperBound == Int.max ? "" : " to \(range.upperBound)"
            throw OptionError.invalidValue(value, option, "must be a whole number from \(range.lowerBound)\(upperBound)")
        }
        return number
    }

    public static func enumCase<Case: RawRepresentable & CaseIterable>(
        _ type: Case.Type, _ value: String, option: String
    ) throws -> Case where Case.RawValue == String {
        guard let enumCase = Case(rawValue: value) else {
            let allowedValues = Case.allCases.map(\.rawValue).joined(separator: ", ")
            throw OptionError.invalidValue(value, option, "must be one of: \(allowedValues)")
        }
        return enumCase
    }
}
