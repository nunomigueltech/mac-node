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
        try rejectLineBreaksAndNul(in: command)

        var words: [String] = []
        var currentWord = ""
        var isInWord = false
        var quoting = Quoting.none
        var scalars = command.unicodeScalars.makeIterator()

        func finishWord() {
            guard isInWord else { return }
            words.append(currentWord)
            currentWord = ""
            isInWord = false
        }

        func append(_ scalar: Unicode.Scalar) {
            currentWord.unicodeScalars.append(scalar)
            isInWord = true
        }

        while let scalar = scalars.next() {
            switch quoting {
            case .single:
                if scalar == "'" { quoting = .none } else { append(scalar) }
            case .double:
                if scalar == "\"" {
                    quoting = .none
                } else if scalar == "\\" {
                    guard let escaped = scalars.next() else { throw Refusal(reason: "unbalanced double quote") }
                    if escaped != "\"" && escaped != "\\" { append(scalar) }
                    append(escaped)
                } else {
                    append(scalar)
                }
            case .none:
                if wordSeparators.contains(scalar) {
                    finishWord()
                } else if scalar == "'" {
                    quoting = .single
                    isInWord = true
                } else if scalar == "\"" {
                    quoting = .double
                    isInWord = true
                } else if scalar == "\\" {
                    guard let escaped = scalars.next() else { throw Refusal(reason: "trailing backslash") }
                    append(escaped)
                } else if unquotedMetacharacters.contains(scalar) {
                    throw Refusal(reason: "unquoted shell metacharacter '\(scalar)'")
                } else {
                    append(scalar)
                }
            }
        }

        switch quoting {
        case .none: break
        case .single: throw Refusal(reason: "unbalanced single quote")
        case .double: throw Refusal(reason: "unbalanced double quote")
        }
        finishWord()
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
