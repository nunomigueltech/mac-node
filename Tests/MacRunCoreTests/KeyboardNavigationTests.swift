import Foundation
import LiveCopyCore
import Testing
import UICore
import XCDriverCore

@testable import MacRunCore

private let appJobText = "20261214-093000-a1b2c3"

struct KeyboardNavigationCommandTests {
    private func parse(_ arguments: [String]) throws -> Command {
        try CommandParser.parse(arguments, now: Date())
    }

    @Test(arguments: [true, false])
    func parsesTheOptionOfALaunch(isOn: Bool) throws {
        let command = try parse(
            ["ui", "launch", "--session", "20261214-093000-a1b2c3", "--keyboard-navigation", String(isOn)])

        guard case .ui(let request) = command else { return #expect(Bool(false), "not a ui command") }
        #expect(request.operation == .launch(arguments: [], isKeyboardNavigationOn: isOn))
    }

    @Test func parsesTheOptionOfALiveSessionStart() throws {
        let command = try parse(
            ["session-start", "--target", "live", "--app-job", appJobText, "--keyboard-navigation", "true"])

        guard case .sessionStart(let request) = command else { return #expect(Bool(false), "not a session start") }
        #expect(request.isKeyboardNavigationOn == true)
    }

    @Test(arguments: ["mac", "ios"])
    func refusesTheOptionOutsideALiveAppAndSaysWhatToUse(target: String) {
        let error = #expect(throws: CommandLineError.self) {
            try parse(["session-start", "--target", target, "--app-job", appJobText, "--keyboard-navigation", "true"])
        }

        #expect(error?.exitCode == 65)
        #expect("\(error!)".contains("Use target live with a macos build"))
    }

    @Test func refusesAValueThatIsNeitherTrueNorFalse() {
        let error = #expect(throws: CommandLineError.self) {
            try parse(["session-start", "--target", "live", "--app-job", appJobText, "--keyboard-navigation", "on"])
        }

        #expect(error?.exitCode == 65)
    }

    @Test func namesTheMacOSAndWhatToDoWhenItCannotBeTurnedOn() {
        let message = KeyboardNavigation.describeFailure(
            .noSwiftUIButton, on: MacOSRelease(version: "28.0.0", build: "27A1"))

        #expect(
            message == "Keyboard navigation could not be turned on in this live app: Tab did not reach a SwiftUI "
                + "button. The likely cause is a macOS change (this Mac runs macOS 28.0.0 (27A1)), so what Tab does "
                + "without it is not a fault of the app. Start without keyboard_navigation for other work, tell the "
                + "owner, and see docs/private-macos-parts.md in the mac-node repository")
    }

    @Test func readsWhatTheKeyboardProofFound() {
        func find(_ log: String, _ exitStatus: String) -> KeyboardNavigation.Problem? {
            LiveCopy.findKeyboardProofProblem(log: log, exitStatus: exitStatus)
        }

        #expect(find("HARNESS PROVE keyboard passed", "exit 0") == nil)
        #expect(find("HARNESS PROVE keyboard failed: Tab did not reach an AppKit button", "exit 93") == .noAppKitButton)
        #expect(find("HARNESS PROVE keyboard passed", "exit 91") == .unproven)
        #expect(find("HARNESS PROVE keyboard failed: words of the app's own", "exit 93") == .unproven)
    }
}

struct KeyboardNavigationSessionTests {
    private let failure = "Keyboard navigation could not be turned on"

    @Test func givesEachLaterStartTheValueOfTheOneBeforeUnlessItSaysOtherwise() throws {
        let client = try RequestingClient(
            [
                .launch(arguments: []), .launch(arguments: [], isKeyboardNavigationOn: false), .terminate,
                .launch(arguments: []),
            ], isKeyboardNavigationOn: true)

        client.runKeeper()

        #expect(client.copies.launches.map(\.isKeyboardNavigationOn) == [true, true, false, false])
        #expect(client.copies.keyboardNavigationProofs == 2)
    }

    @Test func provesNothingForASessionThatNeverAsks() throws {
        let client = try RequestingClient([.launch(arguments: [])])
        client.copies.keyboardNavigationFailure = failure

        client.runKeeper()

        #expect(client.copies.launches.map(\.isKeyboardNavigationOn) == [false, false])
        #expect(client.copies.keyboardNavigationProofs == 0)
    }

    @Test func failsTheStartWithTheReasonWhenItCannotBeTurnedOn() throws {
        let client = try RequestingClient([], isKeyboardNavigationOn: true)
        client.copies.keyboardNavigationFailure = failure

        client.runKeeper()

        let status = try client.environment.store.readStoredStatus(client.id)
        #expect(status.endReason == .startFailed)
        #expect(status.message.contains(failure))
        #expect(client.copies.launches.isEmpty)
    }

    @Test func doesNotKeepAValueWhoseStartFailed() throws {
        let client = try RequestingClient([.launch(arguments: [], isKeyboardNavigationOn: true), .launch(arguments: [])])
        client.copies.keyboardNavigationFailure = failure

        client.runKeeper()

        #expect(client.results.first?.error?.contains(failure) == true)
        #expect(client.results.last?.error == nil)
        #expect(client.copies.launches.map(\.isKeyboardNavigationOn) == [false, false])
    }
}
