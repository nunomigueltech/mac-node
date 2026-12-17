import Foundation
import MacRunCore
import Testing

@testable import DispatchCore

struct DispatchPolicyTests {
    private let policy = DispatchPolicy(
        executableDirectory: URL(filePath: "/opt/test-bin"),
        workspacesRoot: "/srv/workspaces"
    )

    @Test(arguments: [
        "workspace-init", "submit", "job", "results", "cancel", "status", "session-start", "session", "session-end", "ui",
        "workspaces", "gc", "drain", "reap", "doctor",
    ])
    func executesAllowedMacRunSubcommand(subcommand: String) {
        let decision = policy.decide(originalCommand: "mac-run \(subcommand) --id 'a b'")

        #expect(decision == .execute(
            executablePath: "/opt/test-bin/mac-run",
            arguments: ["mac-run", subcommand, "--id", "a b"]
        ))
    }

    @Test(arguments: [
        "mac-run run-job x", "mac-run run-session 20261214-093000-a1b2c3", "mac-run sims-setup", "mac-run bogus",
        "mac-run", "mac-run ''",
    ])
    func refusesOtherMacRunSubcommands(command: String) {
        guard case .refuse(let reason) = policy.decide(originalCommand: command) else {
            Issue.record("expected refusal")
            return
        }
        #expect(reason.contains("workspace-init, submit, job, results, cancel, status, session-start, session, session-end, ui, workspaces, gc, drain, reap, doctor"))
        #expect(!reason.contains("run-session"))
    }

    @Test(arguments: ["/usr/local/bin/mac-run status", "./mac-run status", "../mac-run status"])
    func refusesMacRunGivenAsPath(command: String) {
        #expect(policy.decide(originalCommand: command)
            == .refuse(reason: "command '\(command.split(separator: " ")[0])' is not allowed"))
    }

    @Test func alwaysRunsMacRunFromTheExecutableDirectory() {
        let otherPolicy = DispatchPolicy(executableDirectory: URL(filePath: "/elsewhere"))

        #expect(otherPolicy.decide(originalCommand: "mac-run status")
            == .execute(executablePath: "/elsewhere/mac-run", arguments: ["mac-run", "status"]))
    }

    @Test func handsRsyncServerToRrsyncRestrictedToWorkspaces() {
        let decision = policy.decide(originalCommand: "rsync --server -logDtpre.iLsfxCIvu . ws1/src/")

        #expect(decision == .execute(executablePath: "/opt/test-bin/rrsync", arguments: ["rrsync", "-no-lock", "/srv/workspaces"]))
    }

    @Test func alwaysRunsRrsyncFromTheExecutableDirectory() {
        let otherPolicy = DispatchPolicy(executableDirectory: URL(filePath: "/elsewhere"))

        #expect(otherPolicy.decide(originalCommand: "rsync --server . ws1/")
            == .execute(
                executablePath: "/elsewhere/rrsync",
                arguments: ["rrsync", "-no-lock", MacTestPaths.production.workspacesDirectory.path]
            ))
    }

    @Test func refusesRsyncWithoutServerFlag() {
        #expect(policy.decide(originalCommand: "rsync -a /etc x")
            == .refuse(reason: "rsync is only allowed as 'rsync --server'"))
    }

    @Test(arguments: ["ls /", "sh -c x"])
    func refusesCommandsOutsideTheAllowList(command: String) {
        let program = command.split(separator: " ")[0]

        #expect(policy.decide(originalCommand: command) == .refuse(reason: "command '\(program)' is not allowed"))
    }

    @Test func refusesInteractiveLogin() {
        #expect(policy.decide(originalCommand: nil)
            == .refuse(reason: "no command given; interactive logins are not allowed"))
    }

    @Test(arguments: ["", "  "])
    func refusesEmptyCommand(command: String) {
        #expect(policy.decide(originalCommand: command) == .refuse(reason: "empty command"))
    }

    @Test func refusesMetacharacterCommandWithTheSplittersReason() {
        #expect(policy.decide(originalCommand: "mac-run status; id")
            == .refuse(reason: "unquoted shell metacharacter ';'"))
    }
}
