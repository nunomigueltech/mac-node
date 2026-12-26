import UICore

/// A key with its modifiers, in one form for every way to write it: "⌘>", "⇧⌘." and "⇧⌘>" are the same chord,
/// and an upper-case letter means shift. Kept out of UICore, which `macui` links.
public struct KeyChord: Equatable, Sendable {
    /// What shift makes of the punctuation keys of an ANSI keyboard.
    public static let shiftedPunctuation = [
        "=": "+", "-": "_", ",": "<", ".": ">", "/": "?", "[": "{", "]": "}", ";": ":", "'": "\"", "\\": "|", "`": "~",
    ]
    private static let shiftedDigits = [
        "1": "!", "2": "@", "3": "#", "4": "$", "5": "%", "6": "^", "7": "&", "8": "*", "9": "(", "0": ")",
    ]
    private static let unshifted = Dictionary(
        uniqueKeysWithValues: (Array(shiftedPunctuation) + Array(shiftedDigits)).map { ($0.value, $0.key) })

    private let key: String
    private let modifiers: Set<Modifier>

    /// Whether the chord opens a window of another process: Look Up and the character viewer.
    public var opensSystemWindow: Bool {
        modifiers.isSuperset(of: [.cmd, .control]) && ["d", " "].contains(key)
    }

    /// Whether the chord is ⌘?, which opens the search of the Help menu.
    public var opensHelpSearch: Bool {
        modifiers.isSuperset(of: [.cmd, .shift]) && key == "/"
    }

    public init(key: String, modifiers: Set<Modifier>) {
        let base = Self.unshifted[key] ?? key.lowercased()
        self.key = base
        self.modifiers = base == key ? modifiers : modifiers.union([.shift])
    }
}
