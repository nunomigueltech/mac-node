import Foundation

/// What the user may ask of the app under test, shared by `mac-run ui` and `macui` so both accept the same.
public enum UIRules {
    public static let coordinateRange = 0...10000
    public static let treeDepthRange = 1...50
    public static let scrollAmountRange = 1...20
    public static let defaultScrollAmount = 3
    public static let menuItemCountRange = 1...6
    public static let windowSizeRange = 200...4000

    public static func menuItemCountMessage(command: String, count: Int) -> String {
        "\(command) needs \(menuItemCountRange.lowerBound) to \(menuItemCountRange.upperBound) --item values, got \(count)"
    }

    public static func parseKey(_ name: String) throws -> Key {
        guard let key = Key(name: name) else {
            throw OptionError.invalidValue(name, "--key", "must be one of: \(Key.allNames.joined(separator: ", "))")
        }
        return key
    }
}

extension ParsedOptions {
    /// The element named by `--id` or `--label`; nil when neither is given. Giving both is a usage error.
    public func elementQuery(bothGivenMessage: String = "Pass exactly one of --id or --label") throws -> ElementQuery? {
        switch (try freeFormValue("--id"), try freeFormValue("--label")) {
        case (let identifier?, nil): return .identifier(identifier)
        case (nil, let label?): return .label(label)
        case (nil, nil): return nil
        default: throw OptionError.usage(bothGivenMessage)
        }
    }
}
