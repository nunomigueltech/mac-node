import Foundation
import UICore

struct SessionStartRequest: Equatable {
    let target: SessionTarget
    let appJob: JobID
    let device: String?
    /// Nil for iOS; macOS defaults to the XCTest driver.
    let driver: SessionDriver?
    let client: ClientKind
}

struct SessionQuery: Equatable {
    let id: SessionID
    let waitSeconds: Int
}

extension CommandParser {
    static func parseSessionStart(_ tokens: ArraySlice<String>) throws -> Command {
        let spec = OptionSpec(valued: ["--target", "--app-job", "--device", "--driver", "--client"])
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
        return .sessionStart(
            SessionStartRequest(
                target: target, appJob: appJob, device: device,
                driver: target == .mac ? requestedDriver ?? .xctest : nil,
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
        usage: mac-run session-start --target mac|ios --app-job <job id> [--device <name>] [--driver xctest|macui] [--client agent|ci]

        The app job must have finished with outcome passed, or tests_failed for a unit, ui or all test job,
        on the platform of the target (macos for mac, ios-sim for ios). --device needs --target ios.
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
