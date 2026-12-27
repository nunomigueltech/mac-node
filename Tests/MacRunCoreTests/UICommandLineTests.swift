import Foundation
import Testing
import UICore
import XCDriverCore

@testable import MacRunCore

private let sessionText = "20261214-093000-d4e5f6"
private let now = Date(timeIntervalSince1970: 1_700_000_000)

struct UICommandLineTests {
    private func parse(_ action: String, _ options: [String] = []) throws -> UIOperation {
        let arguments = ["ui", action, "--session", sessionText] + options
        guard case .ui(let request) = try CommandParser.parse(arguments, now: now) else {
            throw CommandLineError.internalFailure("not a ui command")
        }
        return request.operation
    }

    private func exitCode(_ action: String, _ options: [String] = []) -> Int32? {
        do {
            _ = try parse(action, options)
            return nil
        } catch let error as CommandLineError {
            return error.exitCode
        } catch {
            return nil
        }
    }

    // MARK: Mouse and menus

    @Test func parsesARightDoubleClickHoverAndMenuList() throws {
        #expect(
            try parse("tap", ["--id", "row", "--button", "right", "--count", "2"])
                == .tap(.element(.identifier("row")), button: .right, count: 2))
        #expect(try parse("hover", ["--label", "Read"]) == .hover(.element(.label("Read"))))
        #expect(try parse("menu-list") == .menuList(path: []))
        #expect(try parse("menu-list", ["--item", "View"]) == .menuList(path: ["View"]))
    }

    @Test func rejectsAnUnknownButtonOrThreeClicks() {
        #expect(exitCode("tap", ["--id", "row", "--button", "middle"]) == 65)
        #expect(exitCode("tap", ["--id", "row", "--count", "3"]) == 65)
        #expect(exitCode("hover") == 64)
    }

    @Test func allowsTheMouseAndMenuActionsInLiveSessionsOnly() throws {
        let liveOnly = [
            try parse("tap", ["--id", "row", "--button", "right"]), try parse("tap", ["--id", "row", "--count", "2"]),
            try parse("hover", ["--id", "row"]), try parse("menu-list"),
            try parse("tap", ["--id", "row", "--modifier", "shift"]),
        ]
        for operation in liveOnly {
            #expect(operation.isSupported(on: .live))
            #expect(!operation.isSupported(on: .mac))
            #expect(!operation.isSupported(on: .ios))
        }
        #expect(try parse("tap", ["--id", "row"]).isSupported(on: .ios))
    }

    @Test func parsesAClickWithModifiersForALeftClickOnly() throws {
        #expect(
            try parse("tap", ["--id", "row", "--modifier", "cmd", "--modifier", "shift", "--count", "2"])
                == .tap(.element(.identifier("row")), count: 2, modifiers: [.cmd, .shift]))
        #expect(exitCode("tap", ["--id", "row", "--button", "right", "--modifier", "cmd"]) == 64)
        #expect(exitCode("tap", ["--id", "row", "--modifier", "fn"]) == 65)
    }

    @Test func allowsDragAndScrollInLiveSessions() throws {
        #expect(try parse("drag", ["--from-id", "a", "--to-id", "b"]).isSupported(on: .live))
        #expect(try parse("scroll", ["--direction", "down"]).isSupported(on: .live))
    }

    // MARK: Structure

    @Test func parsesTheSessionAndAnActionWithoutOptions() throws {
        let command = try CommandParser.parse(["ui", "screenshot", "--session", sessionText], now: now)

        let id = try #require(SessionID(validating: sessionText))
        #expect(command == .ui(UIRequest(sessionID: id, action: .screenshot, operation: .screenshot)))
    }

    @Test func showsTheUsageForHelp() throws {
        #expect(try CommandParser.parse(["ui", "--help"], now: now) == .help(Usage.ui))
        #expect(try CommandParser.parse(["--help"], now: now) == .help(Usage.general))
        #expect(Usage.general.contains("  ui  "))
    }

    @Test func rejectsMissingOrUnknownActionsAndSessions() {
        #expect(exitCode("") == 64)
        #expect(exitCode("explode") == 64)
        #expect((try? CommandParser.parse(["ui"], now: now)) == nil)
        #expect((try? CommandParser.parse(["ui", "--session", sessionText], now: now)) == nil)
        do {
            _ = try CommandParser.parse(["ui", "screenshot"], now: now)
            Issue.record("a missing --session was accepted")
        } catch let error as CommandLineError {
            #expect(error.exitCode == 64)
        } catch {
            Issue.record("unexpected error \(error)")
        }
        do {
            _ = try CommandParser.parse(["ui", "screenshot", "--session", "nope"], now: now)
            Issue.record("a bad session id was accepted")
        } catch let error as CommandLineError {
            #expect(error.exitCode == 65)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func rejectsOptionsThatTheActionDoesNotTake() {
        #expect(exitCode("screenshot", ["--id", "x"]) == 64)
        #expect(exitCode("tap", ["--text", "x", "--id", "y"]) == 64)
        #expect(exitCode("type", ["--text", "x", "--id", "y"]) == 64)
        #expect(exitCode("wait-for", ["--id", "x", "--x", "1", "--y", "2"]) == 64)
        #expect(exitCode("scroll", ["--direction", "up", "--id", "x"]) == 64)
        #expect(exitCode("launch", ["--gone"]) == 64)
    }

    // MARK: Targets

    @Test func parsesEachKindOfTarget() throws {
        #expect(try parse("tap", ["--id", "save"]) == .tap(.element(.identifier("save"))))
        #expect(try parse("tap", ["--label", "Save"]) == .tap(.element(.label("Save"))))
        #expect(try parse("tap", ["--x", "10", "--y", "20"]) == .tap(.pixel(PixelPoint(x: 10, y: 20))))
    }

    @Test func requiresExactlyOneTarget() {
        #expect(exitCode("tap") == 64)
        #expect(exitCode("tap", ["--id", "a", "--label", "b"]) == 64)
        #expect(exitCode("tap", ["--id", "a", "--x", "1", "--y", "2"]) == 64)
        #expect(exitCode("tap", ["--x", "1"]) == 64)
        #expect(exitCode("wait-for") == 64)
    }

    @Test func rejectsOutOfRangeCoordinates() {
        #expect(exitCode("tap", ["--x", "10001", "--y", "0"]) == 65)
        #expect(exitCode("tap", ["--x", "-1", "--y", "0"]) == 65)
        #expect(exitCode("tap", ["--x", "1.5", "--y", "0"]) == 65)
    }

    // MARK: Drag

    @Test func parsesADragBetweenElementsAndPixelsWithADefaultHold() throws {
        #expect(try parse("drag", ["--from-id", "src", "--to-label", "Target"])
            == .drag(from: .element(.identifier("src")), to: .element(.label("Target")), modifiers: [], holdSeconds: 0.5))
        #expect(try parse("drag", ["--from-x", "10", "--from-y", "20", "--to-x", "30", "--to-y", "40"])
            == .drag(from: .pixel(PixelPoint(x: 10, y: 20)), to: .pixel(PixelPoint(x: 30, y: 40)), modifiers: [], holdSeconds: 0.5))
    }

    @Test func parsesDragModifiersAndHold() throws {
        let operation = try parse(
            "drag", ["--from-label", "A", "--to-id", "b", "--modifier", "option", "--modifier", "shift", "--hold-seconds", "1.25"])

        #expect(operation == .drag(from: .element(.label("A")), to: .element(.identifier("b")), modifiers: [.option, .shift], holdSeconds: 1.25))
    }

    @Test func requiresExactlyOneSourceAndOneTargetForADrag() {
        #expect(exitCode("drag") == 64)
        #expect(exitCode("drag", ["--from-id", "a"]) == 64)
        #expect(exitCode("drag", ["--to-id", "a"]) == 64)
        #expect(exitCode("drag", ["--from-id", "a", "--from-label", "b", "--to-id", "c"]) == 64)
        #expect(exitCode("drag", ["--from-id", "a", "--from-x", "1", "--from-y", "2", "--to-id", "c"]) == 64)
        #expect(exitCode("drag", ["--from-id", "a", "--to-id", "c", "--to-label", "d"]) == 64)
        #expect(exitCode("drag", ["--from-id", "a", "--to-x", "1"]) == 64)
        #expect(exitCode("drag", ["--id", "a", "--to-id", "c"]) == 64)
    }

    @Test func rejectsABadHoldOrModifierOrCoordinateForADrag() {
        let ends = ["--from-id", "a", "--to-id", "b"]
        #expect(exitCode("drag", ends + ["--hold-seconds", "-0.1"]) == 65)
        #expect(exitCode("drag", ends + ["--hold-seconds", "5.1"]) == 65)
        #expect(exitCode("drag", ends + ["--hold-seconds", "soon"]) == 65)
        #expect(exitCode("drag", ends + ["--hold-seconds", "nan"]) == 65)
        #expect(exitCode("drag", ends + ["--modifier", "meta"]) == 65)
        #expect(exitCode("drag", ["--from-id", "-a", "--to-id", "b"]) == 65)
        #expect(exitCode("drag", ["--from-x", "10001", "--from-y", "0", "--to-id", "b"]) == 65)
        #expect(exitCode("drag", ends + ["--hold-seconds", "0"]) == nil)
        #expect(exitCode("drag", ends + ["--hold-seconds", "5"]) == nil)
    }

    // MARK: Flag injection

    @Test func rejectsFreeFormValuesThatCouldBeReadAsFlags() {
        #expect(exitCode("tap", ["--label", "-x"]) == 65)
        #expect(exitCode("tap", ["--id", "--udid"]) == 65)
        #expect(exitCode("wait-for", ["--label", "-x"]) == 65)
        #expect(exitCode("menu-select", ["--item", "File", "--item", "-x"]) == 65)
        #expect(exitCode("open-url", ["--url", "-https://example.com"]) == 65)
    }

    @Test func acceptsLaunchArgumentsThatStartWithADash() throws {
        let operation = try parse("launch", ["--arg", "--fixture=plan", "--arg", "-x"])

        #expect(operation == .launch(arguments: ["--fixture=plan", "-x"]))
        #expect(exitCode("launch", ["--arg", ""]) == 65)
    }

    @Test func rejectsEmptyValuesAndLineBreaksInFreeFormValues() {
        #expect(exitCode("tap", ["--label", ""]) == 65)
        #expect(exitCode("tap", ["--label", "a\nb"]) == 65)
        #expect(exitCode("tap", ["--id", "a\rb"]) == 65)
        #expect(exitCode("launch", ["--arg", "a\0b"]) == 65)
    }

    // MARK: Text

    @Test func acceptsTextThatStartsWithADash() throws {
        #expect(try parse("type", ["--text", "--home=/"]) == .type(text: "--home=/"))
    }

    @Test func rejectsEmptyTextAndTextWithNulOrLineBreaks() {
        #expect(exitCode("type", ["--text", ""]) == 65)
        #expect(exitCode("type", ["--text", "a\nb"]) == 65)
        #expect(exitCode("type", ["--text", "a\r\nb"]) == 65)
        #expect(exitCode("type", ["--text", "a\0b"]) == 65)
        #expect(exitCode("type") == 64)
    }

    // MARK: Numbers

    @Test func enforcesNumericBounds() throws {
        #expect(try parse("tree") == .tree(maxDepth: nil))
        #expect(try parse("tree", ["--max-depth", "50"]) == .tree(maxDepth: 50))
        #expect(exitCode("tree", ["--max-depth", "0"]) == 65)
        #expect(exitCode("tree", ["--max-depth", "51"]) == 65)
        #expect(try parse("logs") == .logs(maxBytes: 65536))
        #expect(exitCode("logs", ["--max-bytes", "0"]) == 65)
        #expect(exitCode("logs", ["--max-bytes", "262145"]) == 65)
        #expect(try parse("scroll", ["--direction", "down"]) == .scroll(.down, amount: 3, at: nil))
        #expect(exitCode("scroll", ["--direction", "down", "--amount", "21"]) == 65)
        #expect(exitCode("scroll", ["--direction", "sideways"]) == 65)
        #expect(exitCode("scroll", ["--direction", "down", "--x", "5"]) == 64)
        #expect(try parse("wait-for", ["--id", "a"]) == .waitFor(.identifier("a"), timeoutSeconds: 10, toBeGone: false))
        #expect(try parse("wait-for", ["--id", "a", "--gone", "--timeout-seconds", "30"])
            == .waitFor(.identifier("a"), timeoutSeconds: 30, toBeGone: true))
        #expect(exitCode("wait-for", ["--id", "a", "--timeout-seconds", "31"]) == 65)
        #expect(exitCode("wait-for", ["--id", "a", "--timeout-seconds", "0"]) == 65)
        #expect(try parse("window-resize", ["--width", "200", "--height", "4000"]) == .windowResize(width: 200, height: 4000))
        #expect(exitCode("window-resize", ["--width", "199", "--height", "300"]) == 65)
        #expect(exitCode("window-resize", ["--width", "300"]) == 64)
    }

    @Test func enforcesLocationBounds() throws {
        #expect(try parse("set-location", ["--latitude", "-33.86", "--longitude", "151.2"])
            == .setLocation(latitude: -33.86, longitude: 151.2))
        #expect(exitCode("set-location", ["--latitude", "90.1", "--longitude", "0"]) == 65)
        #expect(exitCode("set-location", ["--latitude", "0", "--longitude", "-180.5"]) == 65)
        #expect(exitCode("set-location", ["--latitude", "nan", "--longitude", "0"]) == 65)
        #expect(exitCode("set-location", ["--latitude", "inf", "--longitude", "0"]) == 65)
        #expect(exitCode("set-location", ["--latitude", "0"]) == 64)
    }

    // MARK: Enums

    @Test func parsesKeysAndModifiers() throws {
        #expect(try parse("key", ["--key", "return"]) == .key(try #require(Key(name: "return")), modifiers: []))
        #expect(try parse("key", ["--key", "a", "--modifier", "cmd", "--modifier", "shift"])
            == .key(try #require(Key(name: "a")), modifiers: [.cmd, .shift]))
        #expect(exitCode("key", ["--key", "f13"]) == 65)
        #expect(exitCode("key", ["--key", "a", "--modifier", "super"]) == 65)
        #expect(exitCode("key") == 64)
    }

    @Test func parsesServicesButtonsAndModes() throws {
        #expect(try parse("grant", ["--service", "photos-add"]) == .grant(.photosAdd))
        #expect(exitCode("grant", ["--service", "everything"]) == 65)
        #expect(try parse("device", ["--action", "siri"]) == .device(.siri))
        #expect(exitCode("device", ["--action", "power"]) == 65)
        #expect(try parse("appearance", ["--mode", "dark"]) == .appearance(.dark))
        #expect(exitCode("appearance", ["--mode", "sepia"]) == 65)
    }

    @Test func allowsAppearanceOnIOSAndInLiveSessionsButNotOnTheDesktop() throws {
        let operation = try parse("appearance", ["--mode", "dark"])

        #expect(operation.isSupported(on: .live))
        #expect(operation.isSupported(on: .ios))
        #expect(!operation.isSupported(on: .mac))
    }

    @Test func everyDocumentedServiceIsAccepted() throws {
        let services = [
            "all", "calendar", "contacts-limited", "contacts", "location", "location-always", "photos-add", "photos",
            "media-library", "microphone", "motion", "reminders", "siri",
        ]
        for service in services {
            _ = try parse("grant", ["--service", service])
        }
        #expect(PrivacyService.allCases.count == services.count)
    }

    // MARK: Swipe, menu, URL, payload

    @Test func parsesBothFormsOfSwipe() throws {
        #expect(try parse("swipe", ["--direction", "left"]) == .swipe(.direction(.left)))
        #expect(try parse("swipe", ["--from-x", "1", "--from-y", "2", "--to-x", "3", "--to-y", "4"])
            == .swipe(.between(from: PixelPoint(x: 1, y: 2), to: PixelPoint(x: 3, y: 4))))
        #expect(exitCode("swipe") == 64)
        #expect(exitCode("swipe", ["--direction", "left", "--from-x", "1", "--from-y", "2", "--to-x", "3", "--to-y", "4"]) == 64)
        #expect(exitCode("swipe", ["--from-x", "1", "--from-y", "2", "--to-x", "3"]) == 64)
    }

    @Test func limitsTheMenuPath() throws {
        #expect(try parse("menu-select", ["--item", "File", "--item", "Open"]) == .menuSelect(items: ["File", "Open"]))
        #expect(exitCode("menu-select") == 64)
        let sevenItems = (1...7).flatMap { ["--item", "Item \($0)"] }
        #expect(exitCode("menu-select", sevenItems) == 64)
    }

    @Test func requiresAUrlWithASchemeOfBoundedLength() throws {
        #expect(try parse("open-url", ["--url", "myapp://item/1"]) == .openURL("myapp://item/1"))
        #expect(exitCode("open-url", ["--url", "no scheme here"]) == 65)
        #expect(exitCode("open-url", ["--url", "example.com/path"]) == 65)
        #expect(exitCode("open-url", ["--url", "https://example.com/" + String(repeating: "a", count: 2048)]) == 65)
        #expect(exitCode("open-url") == 64)
    }

    @Test func requiresAJsonObjectPayloadOfBoundedSize() throws {
        let payload = #"{"aps":{"alert":"Hi"}}"#
        #expect(try parse("push", ["--payload", payload]) == .push(payload: payload))
        #expect(exitCode("push", ["--payload", "[1]"]) == 65)
        #expect(exitCode("push", ["--payload", "not json"]) == 65)
        let tooLarge = #"{"text":""# + String(repeating: "a", count: 4096) + #""}"#
        #expect(exitCode("push", ["--payload", tooLarge]) == 65)
    }
}

struct AXeInvocationTests {
    private let udid = "UDID-1"

    @Test func putsFreeTextAfterTheOptionThatOwnsItAndTheUdidFromTheSession() {
        let arguments = AXeInvocation.tap(.label("a --udid OTHER"), udid: udid)

        #expect(arguments == ["--output", "json", "tap", "--label", "a --udid OTHER", "--udid", udid])
    }

    @Test func buildsKeyAndKeyComboWithHidUsages() throws {
        let returnKey = try #require(Key(name: "return"))
        let letterA = try #require(Key(name: "a"))

        #expect(AXeInvocation.key(returnKey, modifiers: [], udid: udid) == ["--output", "json", "key", "40", "--udid", udid])
        #expect(
            AXeInvocation.key(letterA, modifiers: [.cmd, .shift], udid: udid)
                == ["--output", "json", "key-combo", "--modifiers", "227,225", "--key", "4", "--udid", udid])
    }

    @Test func mapsTheScrollAmountToADistanceWithinAxeBounds() {
        #expect(AXeInvocation.scroll(.up, amount: 3, udid: udid).contains("0.15"))
        #expect(AXeInvocation.scroll(.up, amount: 1, udid: udid).contains("0.05"))
        #expect(AXeInvocation.scroll(.down, amount: 20, udid: udid).contains("0.95"))
    }

    @Test func swipesInADirectionFromTheOppositeEdge() {
        #expect(AXeInvocation.swipe(.up, udid: udid).contains("swipe-from-bottom-edge"))
        #expect(AXeInvocation.swipe(.right, udid: udid).contains("swipe-from-left-edge"))
    }

    @Test func mapsEnvelopeErrorCodesToExitCodes() throws {
        func failure(code: String) -> CommandLineError? {
            let json = #"{"didError":true,"error":{"code":"\#(code)","message":"msg"}}"#
            let output = ProcessOutput(exitStatus: 1, standardOutput: Data(json.utf8), standardError: Data())
            return #expect(throws: CommandLineError.self) { try AXeEnvelope.readResult(of: output) }
        }

        #expect(failure(code: "elementNotFound")?.exitCode == 65)
        #expect(failure(code: "ambiguousElement")?.exitCode == 65)
        #expect(failure(code: "busy")?.exitCode == 75)
        #expect(failure(code: "notBooted")?.exitCode == 70)
        #expect(failure(code: "notBooted")?.description.contains("msg") == true)
    }

    @Test func returnsTheResultOfASuccessfulEnvelope() throws {
        let json = #"{"didError":false,"data":{"result":[{"type":"Application"}]}}"#
        let output = ProcessOutput(exitStatus: 0, standardOutput: Data(json.utf8), standardError: Data())

        let result = try #require(try AXeEnvelope.readResult(of: output))

        #expect(try JSONSerialization.jsonObject(with: result) as? [[String: String]] == [["type": "Application"]])
    }

    @Test func failsOnOutputThatIsNotAnEnvelope() {
        let output = ProcessOutput(exitStatus: 0, standardOutput: Data("hello".utf8), standardError: Data())

        let error = #expect(throws: CommandLineError.self) { try AXeEnvelope.readResult(of: output) }

        #expect(error?.exitCode == 70)
    }
}
