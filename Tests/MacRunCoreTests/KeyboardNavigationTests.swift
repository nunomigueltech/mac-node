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
        func read(_ log: String, _ exitStatus: String) -> LiveCopy.KeyboardProofResult {
            LiveCopy.readKeyboardProof(log: log, exitStatus: exitStatus)
        }

        #expect(read("HARNESS PROVE keyboard passed", "exit 0") == .passed)
        #expect(
            read("HARNESS PROVE keyboard failed: Tab did not reach an AppKit button", "exit 93")
                == .failed(.noAppKitButton))
        #expect(
            read("HARNESS PROVE keyboard passed", "exit 91")
                == .unfinished("the copy ended with exit 91 before the check finished"))
        #expect(
            read("HARNESS PROVE keyboard failed: words of the app's own", "signal 11")
                == .unfinished("the copy ended with signal 11 before the check finished"))
        #expect(read("HARNESS PROVE keyboard skipped: no window", "exit 93") == .unfinished("the app had no window"))
        #expect(read("", "exit 92") == .unfinished("the copy ran out of memory"))
        #expect(read("", "no exit") == .unfinished("the check did not end in time"))
    }

    @Test func doesNotBlameMacOSForACheckThatDidNotFinish() {
        let message = KeyboardNavigation.describeUncheckedStart("the app had no window")

        #expect(
            message == "Keyboard navigation could not be checked in this live app: the app had no window. Tab results "
                + "are not available. Try again, or start without keyboard_navigation for other work")
    }

    @Test func explainsTheHarnessAnswerToAStartWithoutIt() {
        let macOS = MacOSRelease(version: "28.0.0", build: "27A1")
        let answered = LiveCopyError(KeyboardNavigation.Problem.offInAppKit.rawValue)
        let other = LiveCopyError("The app opened no window")

        #expect(
            LiveCopyHost.explainStartError(answered, on: macOS).description
                == KeyboardNavigation.describeFailure(.offInAppKit, on: macOS))
        #expect(LiveCopyHost.explainStartError(other, on: macOS).description == other.description)
    }
}

struct KeyboardNavigationProofTests {
    /// Runs the real host's proof with a script for an app, which writes down what the harness was told to empty.
    @Test(arguments: [true, false])
    func emptiesThePreferencesOnlyAtTheFirstStart(isFirstStart: Bool) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "proof-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = directory.appending(path: "App.app")
        let executable = app.appending(path: "Contents/MacOS/App")
        try FileManager.default.createDirectory(
            at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: [String: Any](), format: .xml, options: 0)
            .write(to: app.appending(path: "Contents/Info.plist"))
        let seen = directory.appending(path: "seen")
        let script = """
            #!/bin/sh
            echo "empties=$HARNESS_EMPTY_PREFERENCES" > '\(seen.path)'
            echo 'HARNESS PROVE keyboard passed' >&2
            """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try Data().write(to: directory.appending(path: LiveCopy.harnessFileName))
        let files = SessionFiles(directory: directory, internalDirectory: directory)
        let host = LiveCopyHost(
            tools: SystemTools(), executableDirectory: directory,
            provenDirectory: directory.appending(path: "proven"))
        var sessionApp = sessionTestApp
        sessionApp.path = app.path
        sessionApp.executableName = "App"

        let didRunProof = try host.proveKeyboardNavigation(
            sessionApp, files: files, fixture: nil, isFirstStart: isFirstStart, log: { _ in }, isAbandoned: { false })
        #expect(didRunProof)

        let expected = isFirstStart ? "empties=1\n" : "empties=\n"
        #expect(try String(contentsOf: seen, encoding: .utf8) == expected)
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
        #expect(client.copies.keyboardNavigationProofs == [true, false])
    }

    @Test func provesNothingForASessionThatNeverAsks() throws {
        let client = try RequestingClient([.launch(arguments: [])])
        client.copies.keyboardNavigationFailure = failure

        client.runKeeper()

        #expect(client.copies.launches.map(\.isKeyboardNavigationOn) == [false, false])
        #expect(client.copies.keyboardNavigationProofs.isEmpty)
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

    @Test(arguments: [false, true])
    func saysThatTheProofLeftTooLittleTimeOnlyWhenOneRan(isProven: Bool) throws {
        let client = try RequestingClient([.launch(arguments: [], isKeyboardNavigationOn: true)])
        client.copies.isKeyboardNavigationProven = isProven
        let clock = client.environment.clock
        client.copies.onLaunch = { number in
            if number == 2 { clock.advance(by: CopyWaits.exitSeconds + CopyWaits.windowSeconds) }
        }

        client.runKeeper()

        let error = try #require(client.results.first?.error)
        #expect(error.contains(KeyboardNavigation.slowStartMessage) == !isProven)
        #expect(error.contains("was given up") == isProven)
    }

    @Test func keepsTheReasonOfAStartThatFailedByItselfAfterTheDeadline() throws {
        let client = try RequestingClient([.launch(arguments: [], isKeyboardNavigationOn: true)])
        let clock = client.environment.clock
        client.copies.onLaunch = { number in
            if number == 2 { clock.advance(by: CopyWaits.exitSeconds + CopyWaits.windowSeconds) }
        }
        client.copies.launchFailure = { $0 == 2 ? "The hidden copy exited" : nil }

        client.runKeeper()

        #expect(client.results.first?.error?.contains("The hidden copy exited") == true)
    }

    @Test func countsTheQuitInTheTimeOfALaterStart() throws {
        let client = try RequestingClient([.launch(arguments: [])])
        let clock = client.environment.clock
        client.copies.onQuit = { clock.advance(by: CopyWaits.exitSeconds) }
        client.copies.onLaunch = { number in
            if number == 2 { clock.advance(by: CopyWaits.windowSeconds) }
        }

        client.runKeeper()

        #expect(client.results.first?.error?.contains("was given up") == true)
    }

    @Test func startsNoAppWhenTheSessionIsEndedDuringTheProof() throws {
        let client = try RequestingClient([.launch(arguments: [], isKeyboardNavigationOn: true)])
        let store = client.environment.store
        let id = client.id
        client.copies.onKeyboardNavigationProof = { try! store.requestEnd(id) }

        client.runKeeper()

        // The keeper ends before the client looks again, so the answer is read where it was left.
        let result = try ContractJSON.read(LiveAppResult.self, from: store.files(for: id).liveAppResult)
        #expect(result.error == LiveAppResult.sessionEndingError)
        #expect(client.copies.launches.count == 1)
    }
}
