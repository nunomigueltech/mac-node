import Foundation

public enum Modifier: String, CaseIterable, Sendable {
    case cmd, shift, option, control

    public var hidUsage: UInt8 {
        switch self {
        case .cmd: 227
        case .shift: 225
        case .option: 226
        case .control: 224
        }
    }

    /// The matching `CGEventFlags` raw value.
    public var eventFlagMask: UInt64 {
        switch self {
        case .cmd: 0x0010_0000
        case .shift: 0x0002_0000
        case .option: 0x0008_0000
        case .control: 0x0004_0000
        }
    }
}

/// A key a client may press: its macOS virtual key code (ANSI layout) and its HID usage (keyboard page).
public struct Key: Equatable, Sendable {
    public let name: String
    public let macKeyCode: UInt16
    public let hidUsage: UInt8

    /// Punctuation may be spelled as its character; the key's name is the word.
    private static let namesByCharacter = ["=": "equal", "-": "minus"]

    public init?(name requestedName: String) {
        let name = Self.namesByCharacter[requestedName] ?? requestedName
        guard let entry = Self.table[name] else { return nil }
        self.name = name
        macKeyCode = entry.macKeyCode
        hidUsage = entry.hidUsage
    }

    public static var allNames: [String] { table.keys.sorted() }

    private static let table: [String: (macKeyCode: UInt16, hidUsage: UInt8)] = {
        var table: [String: (macKeyCode: UInt16, hidUsage: UInt8)] = [
            "return": (36, 40), "escape": (53, 41), "tab": (48, 43), "space": (49, 44),
            "delete": (51, 42), "forward-delete": (117, 76), "up": (126, 82), "down": (125, 81),
            "left": (123, 80), "right": (124, 79), "home": (115, 74), "end": (119, 77),
            "page-up": (116, 75), "page-down": (121, 78), "equal": (24, 46), "minus": (27, 45),
        ]
        let letterMacKeyCodes: [UInt16] = [
            0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6,
        ]
        for (index, macKeyCode) in letterMacKeyCodes.enumerated() {
            let letter = String(UnicodeScalar(UInt8(ascii: "a") + UInt8(index)))
            table[letter] = (macKeyCode, UInt8(4 + index))
        }
        let digitMacKeyCodes: [UInt16] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
        for (digit, macKeyCode) in digitMacKeyCodes.enumerated() {
            table[String(digit)] = (macKeyCode, digit == 0 ? 39 : UInt8(29 + digit))
        }
        return table
    }()
}
