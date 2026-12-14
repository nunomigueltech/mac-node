/// Splits an SSH command line into words the way a POSIX shell would, but with no expansion
/// of any kind. Anything a shell would treat as syntax rather than text is refused.
public enum CommandSplitter {
    public struct Refusal: Error, Equatable {
        public let reason: String
    }

    private static let unquotedMetacharacters: Set<Unicode.Scalar> = [
        ";", "|", "&", "$", "`", "<", ">", "(", ")",
    ]
    private static let wordSeparators: Set<Unicode.Scalar> = [" ", "\t"]

    private enum Quoting {
        case none
        case single
        case double
    }

    public static func split(_ command: String) throws -> [String] {
        try splitWithRanges(command).map(\.text)
    }

    /// A word of the command and the part of the command text it was written as, quotes included.
    public struct Word: Equatable {
        public let text: String
        public let range: Range<String.Index>
    }

    public static func splitWithRanges(_ command: String) throws -> [Word] {
        try rejectLineBreaksAndNul(in: command)

        var words: [Word] = []
        var currentWord = ""
        var currentWordStart: String.Index?
        var quoting = Quoting.none
        let scalars = command.unicodeScalars
        var nextIndex = scalars.startIndex

        func nextScalar() -> Unicode.Scalar? {
            guard nextIndex < scalars.endIndex else { return nil }
            defer { nextIndex = scalars.index(after: nextIndex) }
            return scalars[nextIndex]
        }

        func finishWord(endingAt end: String.Index) {
            guard let start = currentWordStart else { return }
            words.append(Word(text: currentWord, range: start..<end))
            currentWord = ""
            currentWordStart = nil
        }

        func startWord(at start: String.Index) {
            if currentWordStart == nil { currentWordStart = start }
        }

        func append(_ scalar: Unicode.Scalar, at start: String.Index) {
            currentWord.unicodeScalars.append(scalar)
            startWord(at: start)
        }

        while true {
            let scalarStart = nextIndex
            guard let scalar = nextScalar() else { break }
            switch quoting {
            case .single:
                if scalar == "'" { quoting = .none } else { append(scalar, at: scalarStart) }
            case .double:
                if scalar == "\"" {
                    quoting = .none
                } else if scalar == "\\" {
                    guard let escaped = nextScalar() else { throw Refusal(reason: "unbalanced double quote") }
                    if escaped != "\"" && escaped != "\\" { append(scalar, at: scalarStart) }
                    append(escaped, at: scalarStart)
                } else {
                    append(scalar, at: scalarStart)
                }
            case .none:
                if wordSeparators.contains(scalar) {
                    finishWord(endingAt: scalarStart)
                } else if scalar == "'" {
                    quoting = .single
                    startWord(at: scalarStart)
                } else if scalar == "\"" {
                    quoting = .double
                    startWord(at: scalarStart)
                } else if scalar == "\\" {
                    guard let escaped = nextScalar() else { throw Refusal(reason: "trailing backslash") }
                    append(escaped, at: scalarStart)
                } else if unquotedMetacharacters.contains(scalar) {
                    throw Refusal(reason: "unquoted shell metacharacter '\(scalar)'")
                } else {
                    append(scalar, at: scalarStart)
                }
            }
        }

        switch quoting {
        case .none: break
        case .single: throw Refusal(reason: "unbalanced single quote")
        case .double: throw Refusal(reason: "unbalanced double quote")
        }
        finishWord(endingAt: scalars.endIndex)
        return words
    }

    private static func rejectLineBreaksAndNul(in command: String) throws {
        for scalar in command.unicodeScalars {
            switch scalar {
            case "\0": throw Refusal(reason: "NUL character")
            case "\n": throw Refusal(reason: "newline character")
            case "\r": throw Refusal(reason: "carriage return character")
            default: continue
            }
        }
    }
}
