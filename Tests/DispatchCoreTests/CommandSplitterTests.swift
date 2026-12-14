import Testing

@testable import DispatchCore

struct CommandSplitterTests {
    @Test func splitsPlainWords() throws {
        #expect(try CommandSplitter.split("mac-run status job1") == ["mac-run", "status", "job1"])
    }

    @Test func treatsRepeatedSpacesAndTabsAsOneSeparator() throws {
        #expect(try CommandSplitter.split("  a \t  b\t") == ["a", "b"])
    }

    @Test func keepsSpacesInsideSingleQuotes() throws {
        #expect(try CommandSplitter.split("echo 'a  b' c") == ["echo", "a  b", "c"])
    }

    @Test func keepsBackslashLiteralInsideSingleQuotes() throws {
        #expect(try CommandSplitter.split(#"'a\b'"#) == [#"a\b"#])
    }

    @Test func unescapesQuoteAndBackslashInsideDoubleQuotes() throws {
        #expect(try CommandSplitter.split(#"x "say \"hi\" \\ done""#) == ["x", #"say "hi" \ done"#])
    }

    @Test func keepsOtherBackslashesInsideDoubleQuotes() throws {
        #expect(try CommandSplitter.split(#""a\nb""#) == [#"a\nb"#])
    }

    @Test func backslashOutsideQuotesEscapesNextCharacter() throws {
        #expect(try CommandSplitter.split(#"a\ b c\;d"#) == ["a b", "c;d"])
    }

    @Test func joinsAdjacentQuotedAndUnquotedParts() throws {
        #expect(try CommandSplitter.split(#"pre'fix 'x"y z""#) == ["prefix xy z"])
    }

    @Test func keepsEmptyQuotedWord() throws {
        #expect(try CommandSplitter.split("a '' b") == ["a", "", "b"])
    }

    @Test(arguments: ["", "   ", "\t "])
    func returnsNoWordsForBlankInput(command: String) throws {
        #expect(try CommandSplitter.split(command).isEmpty)
    }

    @Test(arguments: [";", "|", "&", "$", "`", "<", ">", "(", ")"])
    func refusesUnquotedMetacharacter(metacharacter: String) {
        #expect(throws: CommandSplitter.Refusal.self) {
            try CommandSplitter.split("a \(metacharacter) b")
        }
    }

    @Test func namesTheMetacharacterInTheRefusal() {
        #expect(throws: CommandSplitter.Refusal(reason: "unquoted shell metacharacter ';'")) {
            try CommandSplitter.split("a;b")
        }
    }

    @Test func acceptsMetacharactersInsideQuotes() throws {
        #expect(try CommandSplitter.split(#"xcodebuild -scheme 'A&B' "c;d" '$(x)'"#)
            == ["xcodebuild", "-scheme", "A&B", "c;d", "$(x)"])
    }

    @Test(arguments: ["a\0b", "a\nb", "a\rb", "a\r\nb", "'a\nb'", "\"a\0b\"", "'a\rb'"])
    func refusesNulAndLineBreaksEvenInsideQuotes(command: String) {
        #expect(throws: CommandSplitter.Refusal.self) {
            try CommandSplitter.split(command)
        }
    }

    @Test(arguments: ["'abc", "\"abc", "\"abc\\", "abc\\"])
    func refusesUnbalancedQuotesAndTrailingBackslash(command: String) {
        #expect(throws: CommandSplitter.Refusal.self) {
            try CommandSplitter.split(command)
        }
    }

    @Test func reportsTheSourceRangeOfEachWordIncludingItsQuotes() throws {
        let command = "ab 'c d'  \"e\"x"

        let words = try CommandSplitter.splitWithRanges(command)

        #expect(words.map(\.text) == ["ab", "c d", "ex"])
        #expect(words.map { String(command[$0.range]) } == ["ab", "'c d'", "\"e\"x"])
    }
}
