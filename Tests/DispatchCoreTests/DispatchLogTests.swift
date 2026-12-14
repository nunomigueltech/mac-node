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
}
