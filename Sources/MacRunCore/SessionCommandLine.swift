import Foundation
import UICore
import XCDriverCore

struct SessionStartRequest: Equatable {
    let target: SessionTarget
    let appJob: JobID
    let device: String?
    /// Nil for iOS; macOS defaults to the XCTest driver.
    let driver: SessionDriver?
    /// Set for live sessions only; nil starts the app with an empty store.
    var fixture: String? = nil
    /// Set for live sessions only.
    var isKeyboardNavigationOn: Bool? = nil
    let client: ClientKind
}

struct SessionQuery: Equatable {
    let id: SessionID
    let waitSeconds: Int
}

extension CommandParser {
    static func parseSessionStart(_ tokens: ArraySlice<String>) throws -> Command {
        let spec = OptionSpec(valued: [
            "--target", "--app-job", "--device", "--driver", "--fixture", "--keyboard-navigation", "--client",
        ])
        let arguments = try ParsedOptions(tokens, spec: spec, subcommand: "session-start", positionalCount: 0)

        let target = try arguments.requiredEnumCase(SessionTarget.self, "--target")
        let appJobText = try OptionValue.freeForm(arguments.requiredValue("--app-job"), option: "--app-job")
        guard let appJob = JobID(validating: appJobText) else {
            throw CommandLineError.invalidInput(
                "Invalid value \(appJobText.debugDescription) for --app-job: expected a job id "
                    + "(YYYYMMDD-HHMMSS-xxxxxx) as printed by 'mac-run submit'")
        }
        let device = try arguments.freeFormValue("--device")
        if device != nil && target != .ios {
            throw CommandLineError.invalidInput("--device only applies to --target ios; remove it for mac")
        }
        let requestedDriver = try arguments.enumCase(SessionDriver.self, "--driver")
        if requestedDriver != nil && target != .mac {
            throw CommandLineError.invalidInput("--driver only applies to --target mac; remove it for ios")
        }
        let fixture = try arguments.value("--fixture")
        if let fixture {
            guard target == .live else {
                throw CommandLineError.invalidInput("--fixture only applies to --target live; remove it")
            }
            guard fixture.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]*/) != nil else {
                throw CommandLineError.invalidInput(
                    "Invalid value \(fixture.debugDescription) for --fixture: use letters, digits, '.', '_' and '-'")
            }
        }
        let isKeyboardNavigationOn = try parseKeyboardNavigation(arguments)
        guard isKeyboardNavigationOn != true || target == .live else {
            throw CommandLineError.invalidInput(KeyboardNavigation.liveOnlyMessage)
        }
        return .sessionStart(
            SessionStartRequest(
                target: target, appJob: appJob, device: device,
                driver: target == .mac ? requestedDriver ?? .xctest : nil, fixture: fixture,
                isKeyboardNavigationOn: isKeyboardNavigationOn,
                client: try arguments.enumCase(ClientKind.self, "--client") ?? .agent))
    }

    static func parseSession(_ tokens: ArraySlice<String>) throws -> Command {
        let arguments = try ParsedOptions(
            tokens, spec: OptionSpec(valued: ["--wait-seconds"]), subcommand: "session", positionalCount: 1)
        return .session(
            SessionQuery(
                id: try parseSessionID(arguments.positional[0]),
                waitSeconds: try arguments.integer("--wait-seconds", in: waitSecondsRange) ?? 0))
    }

    static func parseSessionID(_ tokens: ArraySlice<String>, subcommand: String) throws -> SessionID {
        let arguments = try ParsedOptions(tokens, spec: OptionSpec(), subcommand: subcommand, positionalCount: 1)
        return try parseSessionID(arguments.positional[0])
    }

    static func parseSessionID(_ text: String) throws -> SessionID {
        guard let id = SessionID(validating: text) else {
            throw CommandLineError.invalidInput(
                "Invalid session id \(text.debugDescription): expected YYYYMMDD-HHMMSS-xxxxxx as printed by 'mac-run session-start'"
            )
        }
        return id
    }
}

extension Usage {
    static let sessionStart = """
        usage: mac-run session-start --target mac|ios|live --app-job <job id> [--device <name>] [--driver xctest|macui] [--fixture <name>] [--keyboard-navigation true|false] [--client agent|ci]

        The app job must have finished with outcome passed, or tests_failed for a unit, ui or all test job,
        on the platform of the target (macos for mac, ios-sim for ios). --device needs --target ios.
        --target live starts a hidden copy of the macOS Debug app (Carrel Writer only), without the shared desktop;
        --fixture names the prepared data it starts with, and without it the copy starts with an empty store.
        --keyboard-navigation true (--target live with a macos build only) switches macOS's "Keyboard navigation" on for
        the copy alone, so that Tab reaches buttons.
        --driver needs --target mac: xctest (default) needs no privacy grants, macui needs its Accessibility and Screen Recording grants.
        Prints the session id at once; poll it with 'mac-run session <id>'. Default --client agent.
        """

    static let session = """
        usage: mac-run session <id> [--wait-seconds 0..60]

        Prints the session's state. With --wait-seconds it returns as soon as the state changes or the session ends.
        """

    static let sessionEnd = "usage: mac-run session-end <id>"
    static let runSession = "usage: mac-run run-session <id>   (internal; started by session-start)"
}
