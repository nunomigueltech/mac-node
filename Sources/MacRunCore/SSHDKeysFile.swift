import Foundation

/// Which file sshd reads for a user's public keys, as far as the config files can tell.
enum SSHDKeysLocation: Equatable {
    /// Every `AuthorizedKeysFile` word is below the user's home and one of them is `.ssh/authorized_keys`.
    case homeFile(String)
    /// A single absolute path outside the user's home, such as a root-managed `/etc/ssh/authorized_keys/%u`.
    case outsideHomeFile(String)
    /// Nothing is guessed: the reason names what stopped the reading.
    case undetermined(String)
}

/// How the sshd config files are read. A closure fails by returning nil (text) or nothing (pattern).
struct SSHDConfigFiles: Sendable {
    let readText: @Sendable (String) -> String?
    /// The paths matching an `Include` pattern, sorted.
    let expandPattern: @Sendable (String) -> [String]

    static let production = SSHDConfigFiles(
        readText: { try? String(contentsOfFile: $0, encoding: .utf8) },
        expandPattern: { pattern in
            var matches = glob_t()
            defer { globfree(&matches) }
            guard glob(pattern, 0, nil, &matches) == 0 else { return [] }
            return (0..<Int(matches.gl_pathc)).compactMap { matches.gl_pathv[$0].map { String(cString: $0) } }
        })
}

/// Reads sshd's config the way sshd does: top to bottom, `Include` in place, the first value of a keyword wins, and a
/// `Match` block lasts until the next `Match` or the end of its file. Only `Match User <list>` is evaluated. Lines are
/// split on whitespace, so a relevant line that uses quotes or `=` is not read.
struct SSHDKeysFileFinder {
    static let defaultKeysFileWords = [".ssh/authorized_keys", ".ssh/authorized_keys2"]
    private static let relevantKeywords = ["match", "include", "authorizedkeysfile", "authorizedkeyscommand"]
    /// The characters `install/mac.sh` accepts in an `AuthorizedKeysFile` word.
    private static let acceptedWordCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/%-")
    private static let configDirectory = "/etc/ssh"
    private static let maximumIncludeDepth = 16

    let userName: String
    let homeDirectory: String
    let files: SSHDConfigFiles

    private enum MatchState: Equatable {
        case applies
        case doesNotApply
        case cannotEvaluate(String)
    }

    /// The first value of one keyword that applies to the user, unless an earlier block could have set it.
    private enum FirstValue<Value> {
        case unset
        case set(Value)
        case blocked(String)

        mutating func record(_ value: Value, in state: MatchState, at location: String) {
            guard case .unset = self else { return }
            switch state {
            case .applies: self = .set(value)
            case .doesNotApply: break
            case .cannotEvaluate(let matchLine): self = .blocked("\(location) is inside \"\(matchLine)\", which cannot be evaluated here")
            }
        }
    }

    private struct Reading {
        var keysFileWords = FirstValue<[String]>.unset
        var keysCommand = FirstValue<String>.unset
        var unreadablePath: String?
        var unreadForm: String?
    }

    func find(configPath: String) -> SSHDKeysLocation {
        var reading = Reading()
        read(path: configPath, depth: 0, startingWith: .applies, into: &reading)
        if let unreadablePath = reading.unreadablePath { return .undetermined("cannot read \(unreadablePath)") }
        if let unreadForm = reading.unreadForm { return .undetermined(unreadForm) }
        switch reading.keysCommand {
        case .blocked(let reason): return .undetermined(reason)
        case .set(let command) where command != "none":
            return .undetermined("sshd also takes keys from AuthorizedKeysCommand \(command)")
        case .set, .unset: break
        }
        switch reading.keysFileWords {
        case .blocked(let reason): return .undetermined(reason)
        case .set(let words): return classify(words: words)
        case .unset: return classify(words: Self.defaultKeysFileWords)
        }
    }

    private func read(path: String, depth: Int, startingWith inheritedState: MatchState, into reading: inout Reading) {
        guard depth <= Self.maximumIncludeDepth else {
            reading.unreadablePath = reading.unreadablePath ?? "\(path) (Include nested deeper than \(Self.maximumIncludeDepth))"
            return
        }
        guard let text = files.readText(path) else {
            reading.unreadablePath = reading.unreadablePath ?? path
            return
        }
        var state = inheritedState
        for (index, line) in text.components(separatedBy: "\n").enumerated() {
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init).prefix { !$0.hasPrefix("#") }
            guard let keyword = words.first?.lowercased() else { continue }
            let arguments = Array(words.dropFirst())
            let location = "\(path) line \(index + 1)"
            let isRelevant = Self.relevantKeywords.contains { keyword.hasPrefix($0) }
            if isRelevant, words.contains(where: { $0.contains("\"") || $0.contains("=") }) {
                reading.unreadForm = reading.unreadForm ?? "\(location) uses quotes or \"=\", a form that is not read here"
                continue
            }
            switch keyword {
            case "match": state = evaluateMatch(arguments, line: words.joined(separator: " "))
            case "include":
                for pattern in arguments {
                    let absolutePattern = pattern.hasPrefix("/") ? pattern : "\(Self.configDirectory)/\(pattern)"
                    for includedPath in files.expandPattern(absolutePattern) {
                        read(path: includedPath, depth: depth + 1, startingWith: state, into: &reading)
                    }
                }
            case "authorizedkeysfile": reading.keysFileWords.record(arguments, in: state, at: "AuthorizedKeysFile in \(location)")
            case "authorizedkeyscommand":
                reading.keysCommand.record(arguments.joined(separator: " "), in: state, at: "AuthorizedKeysCommand in \(location)")
            default: break
            }
        }
    }

    private func evaluateMatch(_ arguments: [String], line: String) -> MatchState {
        guard arguments.count == 2, arguments[0].lowercased() == "user" else { return .cannotEvaluate(line) }
        return Self.matchesPatternList(arguments[1], userName) ? .applies : .doesNotApply
    }

    /// A comma separated list of patterns with `*` and `?`; a `!` pattern that matches rules the whole list out.
    static func matchesPatternList(_ list: String, _ value: String) -> Bool {
        var isMatched = false
        for entry in list.split(separator: ",").map(String.init) {
            let isNegated = entry.hasPrefix("!")
            let pattern = isNegated ? String(entry.dropFirst()) : entry
            guard fnmatch(pattern, value, 0) == 0 else { continue }
            if isNegated { return false }
            isMatched = true
        }
        return isMatched
    }

    /// The words follow what `install/mac.sh` accepts: all below the home (one of them its `.ssh/authorized_keys`), or one
    /// absolute path outside it.
    private func classify(words: [String]) -> SSHDKeysLocation {
        var paths: [String] = []
        for word in words {
            guard let path = expand(word) else { return .undetermined("AuthorizedKeysFile has the word \(word), which is not handled here") }
            paths.append(path)
        }
        let ownKeysFile = "\(homeDirectory)/.ssh/authorized_keys"
        let belowHome = paths.filter { $0.hasPrefix(homeDirectory + "/") }
        if belowHome.count == paths.count {
            return paths.contains(ownKeysFile)
                ? .homeFile(ownKeysFile) : .undetermined("sshd does not read \(ownKeysFile) (AuthorizedKeysFile is \(words.joined(separator: " ")))")
        }
        if paths.count == 1, belowHome.isEmpty { return .outsideHomeFile(paths[0]) }
        return .undetermined("AuthorizedKeysFile is \(words.joined(separator: " ")), a mix of paths this check does not handle")
    }

    /// `%h`, `%u` and `%%` expanded and a relative path made absolute below the home; nil for anything else.
    private func expand(_ word: String) -> String? {
        var expanded = ""
        var remaining = Substring(word)
        while let character = remaining.popFirst() {
            guard character == "%" else {
                expanded.append(character)
                continue
            }
            switch remaining.popFirst() {
            case "h": expanded += homeDirectory
            case "u": expanded += userName
            case "%": expanded += "%"
            default: return nil
            }
        }
        guard word.allSatisfy(Self.acceptedWordCharacters.contains), !expanded.isEmpty, expanded != "none",
            !expanded.split(separator: "/").contains("..")
        else { return nil }
        return expanded.hasPrefix("/") ? expanded : "\(homeDirectory)/\(expanded)"
    }
}
