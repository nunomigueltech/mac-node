import Foundation
import Testing

@testable import DispatchCore

struct DispatchLogTests {
    private let time = Date(timeIntervalSince1970: 1_700_000_000)

    private func parse(_ line: String) throws -> [String: String] {
        try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String])
    }

    @Test func recordsAllowedRequestWithoutReason() throws {
        let decision = DispatchDecision.execute(executablePath: "/x/mac-run", arguments: ["mac-run"])

        let fields = try parse(DispatchLog.formatLine(time: time, originalCommand: "mac-run status", decision: decision))

        #expect(fields["verdict"] == "allowed")
        #expect(fields["command"] == "mac-run status")
        #expect(fields["time"] == "2023-11-14T22:13:20Z")
        #expect(fields["reason"] == nil)
    }

    @Test func recordsRefusalReason() throws {
        let line = DispatchLog.formatLine(time: time, originalCommand: "ls /", decision: .refuse(reason: "nope"))

        let fields = try parse(line)

        #expect(fields["verdict"] == "refused")
        #expect(fields["reason"] == "nope")
    }

    @Test func omitsCommandWhenNoneWasGiven() throws {
        let line = DispatchLog.formatLine(time: time, originalCommand: nil, decision: .refuse(reason: "none"))

        #expect(try parse(line)["command"] == nil)
    }

    @Test func truncatesLongCommandsWithMarker() throws {
        let command = String(repeating: "a", count: 2000)

        let line = DispatchLog.formatLine(time: time, originalCommand: command, decision: .refuse(reason: "r"))

        #expect(try parse(line)["command"] == String(repeating: "a", count: 1024) + "…")
    }

    @Test func keepsCommandOfExactlyMaximumLengthUntouched() throws {
        let command = String(repeating: "a", count: 1024)

        let line = DispatchLog.formatLine(time: time, originalCommand: command, decision: .refuse(reason: "r"))

        #expect(try parse(line)["command"] == command)
    }

    @Test func producesSingleLineEvenWhenCommandContainsNewlines() throws {
        let line = DispatchLog.formatLine(time: time, originalCommand: "a\nb\r\nc", decision: .refuse(reason: "r"))

        #expect(!line.contains("\n"))
        #expect(try parse(line)["command"] == "a\nb\r\nc")
    }

    @Test func redactsTheValueAfterText() throws {
        let command = "mac-run ui type --session 20261214-093000-a1b2c3 --text 'hunter2 and more' --x 1"

        let line = DispatchLog.formatLine(
            time: time, originalCommand: command, decision: .execute(executablePath: "/x/mac-run", arguments: []))

        #expect(try parse(line)["command"] == "mac-run ui type --session 20261214-093000-a1b2c3 --text <redacted> --x 1")
    }

    @Test func redactsTheValueAfterPayload() throws {
        let command = #"mac-run ui push --session 20261214-093000-a1b2c3 --payload '{"aps":{"alert":"secret"}}'"#

        let line = DispatchLog.formatLine(
            time: time, originalCommand: command, decision: .execute(executablePath: "/x/mac-run", arguments: []))

        #expect(try parse(line)["command"] == "mac-run ui push --session 20261214-093000-a1b2c3 --payload <redacted>")
    }

    @Test func redactsAValueThatStartsWithADashAndAnUnquotedOne() {
        #expect(DispatchLog.redactingSecrets("mac-run ui type --text -secret") == "mac-run ui type --text <redacted>")
        #expect(DispatchLog.redactingSecrets("mac-run ui type --text secret") == "mac-run ui type --text <redacted>")
        #expect(DispatchLog.redactingSecrets("mac-run ui type --text \"a b\" --payload x")
            == "mac-run ui type --text <redacted> --payload <redacted>")
    }

    @Test func redactsBeforeTruncating() throws {
        let command = "mac-run ui type --text '" + String(repeating: "s", count: 2000) + "'"

        let line = DispatchLog.formatLine(time: time, originalCommand: command, decision: .refuse(reason: "r"))

        #expect(try parse(line)["command"] == "mac-run ui type --text <redacted>")
    }

    @Test func cutsACommandThatCannotBeSplitRightAfterTheSecretOption() {
        #expect(DispatchLog.redactingSecrets("mac-run ui type --text 'unbalanced; secret")
            == "mac-run ui type --text <redacted>")
    }

    @Test func leavesCommandsWithoutSecretOptionsAlone() {
        #expect(DispatchLog.redactingSecrets("mac-run ui tap --label 'Text'") == "mac-run ui tap --label 'Text'")
        #expect(DispatchLog.redactingSecrets("mac-run status") == "mac-run status")
    }

    @Test func doesNotRedactWhenTheSecretOptionHasNoValue() {
        #expect(DispatchLog.redactingSecrets("mac-run ui type --text") == "mac-run ui type --text")
    }
}
