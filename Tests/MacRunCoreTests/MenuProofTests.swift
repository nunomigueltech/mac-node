import Testing

@testable import MacRunCore

@Suite struct MenuProofTests {
    private func problem(_ lines: [String], _ exitStatus: String) -> String? {
        LiveCopy.findMenuProofProblem(log: lines.joined(separator: "\n"), exitStatus: exitStatus)
    }

    @Test func passesOnlyWithItsLineAndACleanExit() {
        #expect(problem(["HARNESS PROVE menu presenting", "HARNESS PROVE menu passed"], "exit 0") == nil)
        #expect(problem([], "exit 0") != nil)
    }

    @Test func namesWhatFailed() {
        #expect(problem(["HARNESS PROVE menu failed: missing a.b:"], "exit 93") == "missing a.b:")
        #expect(
            problem(["HARNESS PROVE menu presenting"], "no exit")
                == "the check did not finish (no exit) while it presented the test menu")
        #expect(
            problem([], "signal 11") == "the check did not finish (signal 11) before it presented the test menu")
        #expect(problem(["GUARD FIRED visible-window"], "exit 97") == "a window of the test menu reached the screen")
    }
}
