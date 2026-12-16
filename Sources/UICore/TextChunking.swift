import Foundation

public enum TextChunking {
    /// Splits `text` into pieces of at most `maxUTF16Units` UTF-16 units without splitting a character.
    /// A single character longer than the limit becomes its own piece.
    public static func chunks(of text: String, maxUTF16Units: Int) -> [String] {
        var chunks: [String] = []
        var current = ""
        var currentUnits = 0
        for character in text {
            let units = character.utf16.count
            if currentUnits + units > maxUTF16Units && !current.isEmpty {
                chunks.append(current)
                current = ""
                currentUnits = 0
            }
            current.append(character)
            currentUnits += units
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}
