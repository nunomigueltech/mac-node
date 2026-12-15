import Testing

@testable import UICore

private let targetArguments = ["--pid", "123", "--bundle-id", "dev.macnode.fixture", "--app-path", "/Apps/Fixture.app"]
private let expectedTarget = ExpectedTarget(pid: 123, bundleID: "dev.macnode.fixture", appPath: "/Apps/Fixture.app")

private func parseAction(_ name: String, _ extra: [String]) throws -> TargetAction {
    guard case .targetBound(let target, let action) = try MacUICommandLine.parse([name] + targetArguments + extra)
    else { throw MacUIError.internalFailure("not a target-bound command") }
    #expect(target == expectedTarget)
    return action
}

private func exitCode(_ arguments: [String]) -> Int32? {
    do {
        _ = try MacUICommandLine.parse(arguments)
        return nil
    } catch {
        return (error as? MacUIError)?.exitCode
    }
}

@Test func parsesVersionAndPermissions() throws {
    #expect(try MacUICommandLine.parse(["--version"]) == .version)
    #expect(try MacUICommandLine.parse(["permissions"]) == .permissions(prompt: false))
    #expect(try MacUICommandLine.parse(["permissions", "--prompt"]) == .permissions(prompt: true))
}

@Test func parsesLaunchWithRepeatedArguments() throws {
    let command = try MacUICommandLine.parse([
        "launch", "--app", "/Apps/Fixture.app", "--home", "/s/home-1", "--output-log", "/s/log",
        "--arg", "-AppleInterfaceStyle", "--arg", "Dark",
    ])
    #expect(
        command
            == .launch(
                LaunchRequest(
                    appPath: "/Apps/Fixture.app", homePath: "/s/home-1", outputLogPath: "/s/log",
                    arguments: ["-AppleInterfaceStyle", "Dark"])))
}

@Test func parsesEachTargetBoundAction() throws {
    #expect(try parseAction("terminate", []) == .terminate)
    #expect(try parseAction("capture", ["--output", "/tmp/a.png"]) == .capture(outputPath: "/tmp/a.png"))
    #expect(try parseAction("tree", []) == .tree(maxDepth: 50))
    #expect(try parseAction("tree", ["--max-depth", "3"]) == .tree(maxDepth: 3))
    #expect(try parseAction("press", ["--id", "save"]) == .press(.identifier("save")))
    #expect(try parseAction("press", ["--label", "Save"]) == .press(.label("Save")))
    #expect(try parseAction("click", ["--x", "5", "--y", "6"]) == .click(windowPoint: Point(x: 5, y: 6)))
    #expect(try parseAction("type", ["--text-file", "/dev/null"]) == .type(textFilePath: "/dev/null"))
    #expect(
        try parseAction("key", ["--key", "a", "--modifier", "cmd", "--modifier", "shift"])
            == .key(Key(name: "a")!, modifiers: [.cmd, .shift]))
    #expect(
        try parseAction("scroll", ["--direction", "down"]) == .scroll(direction: .down, amount: 3, windowPoint: nil))
    #expect(try parseAction("menu", ["--item", "File", "--item", "Close"]) == .menu(items: ["File", "Close"]))
    #expect(try parseAction("resize", ["--width", "800", "--height", "600"]) == .resize(width: 800, height: 600))
}

@Test func everyTargetBoundCommandChecksIdentityFirstAndPermissionsLast() {
    let actions: [TargetAction] = [
        .terminate, .capture(outputPath: "/a"), .tree(maxDepth: 1), .press(.label("a")),
        .click(windowPoint: Point(x: 1, y: 1)), .type(textFilePath: "/a"), .key(Key(name: "a")!, modifiers: []),
        .scroll(direction: .up, amount: 1, windowPoint: nil), .menu(items: ["a"]), .resize(width: 300, height: 300),
    ]
    for action in actions {
        let checks = action.requiredChecks
        #expect(checks.first == .identity, "\(action)")
        let permissionIndexes = checks.indices.filter {
            checks[$0] == .accessibilityPermission || checks[$0] == .screenRecordingPermission
        }
        let refusalIndexes = checks.indices.filter { checks[$0] == .pointOnTargetWindow }
        #expect(permissionIndexes.allSatisfy { index in refusalIndexes.allSatisfy { $0 < index } }, "\(action)")
    }
}

@Test func typeAndKeyRecheckIdentity() {
    #expect(TargetAction.type(textFilePath: "/a").requiredChecks.first == .identity)
    #expect(TargetAction.key(Key(name: "a")!, modifiers: []).requiredChecks.first == .identity)
}

@Test func pointActionsCheckThePointBeforeAnyPermission() {
    #expect(
        TargetAction.click(windowPoint: Point(x: 1, y: 1)).requiredChecks
            == [.identity, .pointOnTargetWindow, .accessibilityPermission, .elementAtPointOnTarget])
    #expect(TargetAction.terminate.requiredChecks == [.identity])
}

@Test func rejectsUsageErrorsWithExit64() {
    #expect(exitCode([]) == 64)
    #expect(exitCode(["bogus"]) == 64)
    #expect(exitCode(["click"] + targetArguments) == 64)
    #expect(exitCode(["terminate", "--pid", "123"]) == 64)
    #expect(exitCode(["terminate"] + targetArguments + ["--pid", "5"]) == 64)
    #expect(exitCode(["terminate"] + targetArguments + ["extra"]) == 64)
    #expect(exitCode(["press"] + targetArguments) == 64)
    #expect(exitCode(["press"] + targetArguments + ["--id", "a", "--label", "b"]) == 64)
    #expect(exitCode(["scroll"] + targetArguments + ["--direction", "up", "--x", "5"]) == 64)
}

@Test func rejectsInvalidValuesWithExit65() {
    #expect(exitCode(["click"] + targetArguments + ["--x", "-5", "--y", "1"]) == 65)
    #expect(exitCode(["click"] + targetArguments + ["--x", "10001", "--y", "1"]) == 65)
    #expect(exitCode(["resize"] + targetArguments + ["--width", "199", "--height", "300"]) == 65)
    #expect(exitCode(["key"] + targetArguments + ["--key", "f5"]) == 65)
    #expect(exitCode(["key"] + targetArguments + ["--key", "a", "--modifier", "meta"]) == 65)
    #expect(exitCode(["tree"] + targetArguments + ["--max-depth", "51"]) == 65)
    #expect(exitCode(["terminate", "--pid", "0", "--bundle-id", "a.b", "--app-path", "/A.app"]) == 65)
    #expect(exitCode(["terminate", "--pid", "5", "--bundle-id", "a.b", "--app-path", "/A"]) == 65)
    #expect(exitCode(["terminate", "--pid", "5", "--bundle-id", "a.b", "--app-path", "A.app"]) == 65)
    #expect(exitCode(["menu"] + targetArguments) == 65)
}

@Test func refusesFlagInjectionThroughValues() {
    #expect(exitCode(["press"] + targetArguments + ["--label", "-x"]) == 65)
    #expect(exitCode(["press"] + targetArguments + ["--id", "--pid"]) == 65)
    #expect(exitCode(["menu"] + targetArguments + ["--item", "--pid", "--item", "x"]) == 65)
    #expect(exitCode(["terminate", "--pid", "5", "--bundle-id", "-evil", "--app-path", "/A.app"]) == 65)
    #expect(exitCode(["capture"] + targetArguments + ["--output", "-o"]) == 65)
}

@Test func refusesControlCharactersInFreeFormValues() {
    for value in ["", "a\nb", "a\rb", "a\0b"] {
        #expect(exitCode(["press"] + targetArguments + ["--label", value]) == 65, "\(value.debugDescription)")
    }
}
