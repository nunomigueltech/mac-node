import Foundation
import Testing
import UICore
import XCDriverCore

@testable import MacRunCore

/// Answers `macui` and `axe` the way a healthy Mac would, writes real PNGs for screenshots and hands
/// everything else (macui launch, simctl) to the session test tools. Every call is recorded.
private final class ScriptedUITools: ToolRunning, @unchecked Sendable {
    private let base: FakeSessionTools
    private let stateLock = NSLock()
    private var recordedCalls: [RecordedToolCall] = []
    private var recordedTypedFiles: [TypedFile] = []
    private var failureEnvelope: String?
    private var failingMacUICommand: (name: String, exitStatus: Int32, standardError: String)?
    var windowSize = Size(width: 400, height: 300)
    var screenSize = Size(width: 402, height: 874)

    struct TypedFile {
        let contents: String
        let permissions: Int
    }

    init(base: FakeSessionTools) {
        self.base = base
    }

    var calls: [RecordedToolCall] { stateLock.withLock { recordedCalls } }
    var typedFiles: [TypedFile] { stateLock.withLock { recordedTypedFiles } }

    /// The calls of one tool command: macui `press`, axe `tap`, or `simctl openurl`.
    func calls(_ name: String) -> [[String]] {
        calls.compactMap { call -> [String]? in
            switch URL(filePath: call.executable).lastPathComponent {
            case "macui": return call.arguments.first == name ? call.arguments : nil
            case "axe": return call.arguments.dropFirst(2).first == name ? call.arguments : nil
            default: return call.arguments.dropFirst().first == name ? Array(call.arguments.dropFirst()) : nil
            }
        }
    }

    /// Makes `macui <command>` exit with `exitStatus` (77, refused, by default).
    func failMacUI(
        _ command: String, exitStatus: Int32 = 77, standardError: String = "refused"
    ) {
        stateLock.withLock { failingMacUICommand = (command, exitStatus, standardError) }
    }

    func failAXe(code: String, message: String) {
        stateLock.withLock {
            failureEnvelope = #"{"didError":true,"error":{"code":"\#(code)","message":"\#(message)"}}"#
        }
    }

    func run(
        _ executablePath: String, _ arguments: [String], currentDirectory: URL?, timeoutSeconds: TimeInterval?,
        additionalEnvironment: [String: String]
    ) throws -> ProcessOutput {
        stateLock.withLock {
            recordedCalls.append(
                RecordedToolCall(
                    executable: executablePath, arguments: arguments, timeoutSeconds: timeoutSeconds,
                    environment: additionalEnvironment))
        }
        if arguments.dropFirst().first == "push", let payloadPath = arguments.last { recordFile(atPath: payloadPath) }
        switch URL(filePath: executablePath).lastPathComponent {
        case "macui" where arguments.first != "launch": return try answerMacUI(arguments)
        case "axe" where arguments.first == "--output": return try answerAXe(arguments)
        default:
            return try base.run(
                executablePath, arguments, currentDirectory: currentDirectory, timeoutSeconds: timeoutSeconds,
                additionalEnvironment: additionalEnvironment)
        }
    }

    func runAppendingOutput(
        _ executablePath: String, _ arguments: [String], currentDirectory: URL?, logFile: URL,
        timeoutSeconds: TimeInterval?,
        additionalEnvironment: [String: String], onLaunch: (@Sendable (Int32) -> Void)?
    ) throws -> Int32 {
        0
    }

    private func answerMacUI(_ arguments: [String]) throws -> ProcessOutput {
        recordTypedFile(after: "--text-file", in: arguments)
        if let failure = stateLock.withLock({ failingMacUICommand }), failure.name == arguments.first {
            return ProcessOutput(
                exitStatus: failure.exitStatus, standardOutput: Data(), standardError: Data(failure.standardError.utf8))
        }
        switch arguments.first {
        case "capture":
            try writeScreenshot(after: "--output", in: arguments, size: windowSize)
            return success(#"{"action":"capture","window":{"x":10,"y":20,"width":\#(windowSize.width),"height":\#(windowSize.height)}}"#)
        case "tree":
            return success(
                #"{"action":"tree","window":{"x":10,"y":20,"width":\#(windowSize.width),"height":\#(windowSize.height)},"tree":[{"role":"AXWindow","frame":{"x":0,"y":0,"width":400,"height":300},"enabled":true,"children":[{"role":"AXButton","identifier":"save","label":"Save","frame":{"x":1,"y":2,"width":3,"height":4},"enabled":true,"children":[]}]}]}"#
            )
        default: return success("{}")
        }
    }

    private func answerAXe(_ arguments: [String]) throws -> ProcessOutput {
        recordTypedFile(after: "--file", in: arguments)
        if let failure = stateLock.withLock({ failureEnvelope }) {
            return ProcessOutput(exitStatus: 1, standardOutput: Data(failure.utf8), standardError: Data())
        }
        switch arguments[2] {
        case "describe-ui":
            let root = #"{"type":"Application","AXLabel":"Fixture","frame":{"x":0,"y":0,"width":\#(screenSize.width),"height":\#(screenSize.height)},"children":[{"type":"Button","AXLabel":"Save","AXUniqueId":"save","frame":{"x":1,"y":2,"width":3,"height":4},"children":[]}]}"#
            return success(#"{"didError":false,"data":{"result":[\#(root)]}}"#)
        case "screenshot":
            try writeScreenshot(after: "--output", in: Array(arguments.dropFirst(2)), size: screenSize)
            return success(#"{"didError":false,"data":{"result":null}}"#)
        default: return success(#"{"didError":false,"data":{"result":null}}"#)
        }
    }

    private func recordTypedFile(after option: String, in arguments: [String]) {
        guard let path = value(after: option, in: arguments) else { return }
        recordFile(atPath: path)
    }

    private func recordFile(atPath path: String) {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let permissions = (attributes?[.posixPermissions] as? Int) ?? -1
        stateLock.withLock { recordedTypedFiles.append(TypedFile(contents: contents, permissions: permissions)) }
    }

    private func writeScreenshot(after option: String, in arguments: [String], size: Size) throws {
        let path = try #require(value(after: option, in: arguments))
        let file = URL(filePath: path)
        _ = try writePNG(
            width: Int(size.width), height: Int(size.height), named: file.lastPathComponent,
            in: file.deletingLastPathComponent())
    }

    private func value(after option: String, in arguments: [String]) -> String? {
        arguments.firstIndex(of: option).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    }

    private func success(_ output: String) -> ProcessOutput {
        ProcessOutput(exitStatus: 0, standardOutput: Data(output.utf8), standardError: Data())
    }
}

/// An active session with a fake keeper and scripted tools.
private final class UIScenario: @unchecked Sendable {
    let environment: SessionTestEnvironment
    let tools: ScriptedUITools
    let macRun: MacRun
    let id: SessionID
    private let keeperLock: HeldLock

    init(target: SessionTarget, driver: SessionDriver = .macui) throws {
        let environment = try SessionTestEnvironment()
        self.environment = environment
        let tools = ScriptedUITools(base: environment.tools)
        self.tools = tools
        let clock = environment.clock
        macRun = MacRun(
            paths: environment.paths, clock: { clock.now },
            jobLaunching: JobLaunching(launch: { _ in }, stop: { _, _ in }),
            sessionLaunching: SessionLaunching(launch: { _ in }, stop: { _, _ in }),
            executableDirectory: { environment.executableDirectory },
            readWifiStatus: { nil }, readMemoryPressure: { nil },
            simulatorPoolConfiguration: environment.poolConfiguration, tools: tools,
            desktop: environment.desktop.preparation)
        id = try environment.createSession(target: target, driver: driver)
        keeperLock = try #require(try LockAcquisition.tryAcquire(environment.store.sessionLock(for: id), holder: nil))

        var status = try environment.store.readStoredStatus(id)
        status.state = .active
        switch target {
        case .mac, .live:
            status.app.pid = 4321
            status.homeGeneration = 1
        case .ios:
            let copy = try environment.pool.checkOut(device: nil, slot: .simSlot1, owner: .session(id))
            status.simulator = SessionSimulator(udid: copy.udid, name: copy.name, model: copy.modelName)
        }
        try environment.store.writeStatus(status, for: id)
        try FileManager.default.createDirectory(at: files.internalDirectory, withIntermediateDirectories: true)
        if driver == .xctest {
            try FileManager.default.createDirectory(at: files.xcTestDriverDirectory, withIntermediateDirectories: true)
        }
    }

    deinit { keeperLock.release() }

    var files: SessionFiles { environment.store.files(for: id) }
    var status: SessionStatus { get throws { try environment.store.readStoredStatus(id) } }
    var simulatorUDID: String { get throws { try #require(try status.simulator).udid } }

    @discardableResult
    func ui(_ action: String, _ options: [String] = []) throws -> [String: Any] {
        let result = try macRun.run(arguments: ["ui", action, "--session", id.rawValue] + options)
        guard case .output(let text) = result else { throw CommandLineError.internalFailure("no output") }
        return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func uiFailure(_ action: String, _ options: [String] = []) -> CommandLineError? {
        do {
            _ = try ui(action, options)
            return nil
        } catch let error as CommandLineError {
            return error
        } catch {
            return nil
        }
    }
}

private func screenshot(of output: [String: Any]) throws -> [String: Any] {
    try #require(output["screenshot"] as? [String: Any])
}

/// A macOS session whose actions go to the XCTest driver, played by a fake that sees the requests.
private struct XCTestScenario {
    let scenario: UIScenario
    let driver: FakeXCTestDriver

    /// `windowPoints` is the window's size; the driver's capture is a PNG at two pixels per point.
    init(windowPoints: Size = Size(width: 400, height: 300), answers: [String: DriverResponse] = [:]) throws {
        let scenario = try UIScenario(target: .mac, driver: .xctest)
        self.scenario = scenario
        let pngFolder = scenario.environment.root
        driver = FakeXCTestDriver(directory: scenario.files.xcTestDriverDirectory) { request in
            if case .drag = request.command, let answer = answers["drag"] { return DriverResponse(copying: answer, id: request.id) }
            guard case .macui(let arguments) = request.command else { return DriverResponse(id: request.id) }
            if let answer = arguments.first.flatMap({ answers[$0] }) { return DriverResponse(copying: answer, id: request.id) }
            switch arguments.first {
            case "capture":
                let png = try? writePNG(
                    width: Int(windowPoints.width) * 2, height: Int(windowPoints.height) * 2, named: "driver.png", in: pngFolder)
                return DriverResponse(
                    id: request.id, window: Frame(x: 10, y: 20, width: windowPoints.width, height: windowPoints.height),
                    pngBase64: png.flatMap { try? Data(contentsOf: $0) }?.base64EncodedString())
            case "tree":
                let button = AccessibilityNode(role: "AXButton", identifier: "save", label: "Save", frame: Frame(x: 1, y: 2, width: 3, height: 4))
                let root = AccessibilityNode(role: "AXWindow", frame: Frame(x: 10, y: 20, width: windowPoints.width, height: windowPoints.height), children: [button])
                return DriverResponse(id: request.id, window: root.frame, tree: [root])
            default:
                return DriverResponse(id: request.id)
            }
        }
        driver.start()
    }

    /// The argument lists of the requests, which are `macui`'s own.
    var commands: [[String]] {
        driver.requests.compactMap {
            guard case .macui(let arguments) = $0.command else { return nil }
            return arguments
        }
    }

    var drags: [DriverDrag] {
        driver.requests.compactMap {
            guard case .drag(let drag) = $0.command else { return nil }
            return drag
        }
    }

    /// Every command but `capture`, as its name and its own options without the target options.
    var actionsWithoutTargetOptions: [[String]] {
        commands.filter { $0.first != "capture" }.map { [$0[0]] + $0.dropFirst(7) }
    }

    /// `--pid --bundle-id --app-path`, which come from the session's state.
    static let targetOptions = ["--pid", "4321", "--bundle-id", "dev.macnode.fixture", "--app-path", sessionTestApp.path]
}

extension DriverResponse {
    fileprivate init(copying answer: DriverResponse, id: String) {
        self = answer
        self.id = id
    }
}

/// The hidden copy of a live session, which answers one request with a picture and the cursor in it.
private func answerOneCapture(of scenario: UIScenario, cursor: String?) throws {
    let files = scenario.files.liveCopyFiles
    #expect(mkfifo(files.requestFIFO.path, 0o600) == 0)
    let png = try writePNG(width: 800, height: 600, named: "copy.png", in: scenario.environment.root)
    let pictureBase64 = try Data(contentsOf: png).base64EncodedString()
    // Opened for both, so that a reader is there before the request is written and no open waits.
    let requests = open(files.requestFIFO.path, O_RDWR)
    Thread.detachNewThread {
        defer { close(requests) }
        var line = Data()
        var byte: UInt8 = 0
        while read(requests, &byte, 1) == 1 {
            if byte != UInt8(ascii: "\n") {
                line.append(byte)
                continue
            }
            guard let request = try? DriverJSON.decodeLiveRequest(from: line) else {
                line = Data()
                continue
            }
            var response = DriverResponse(
                id: request.id, window: Frame(x: 0, y: 0, width: 400, height: 300), pngBase64: pictureBase64)
            response.cursor = cursor
            let reply = (try? DriverJSON.encode(response)) ?? Data()
            try? (reply + Data("\n".utf8)).write(to: files.replyFile)
            return
        }
    }
}

struct LiveCursorTests {
    @Test(arguments: ["pointingHand", "hidden", nil])
    func aLiveScreenshotNamesTheCursorThatTheCopyNames(cursor: String?) throws {
        let scenario = try UIScenario(target: .live)
        try answerOneCapture(of: scenario, cursor: cursor)

        let image = try screenshot(of: try scenario.ui("screenshot"))

        #expect(image["cursor"] as? String == cursor)
        #expect(image.keys.contains("cursor") == (cursor != nil))
    }
}

struct LiveOnlyActionTests {
    @Test(arguments: [SessionTarget.mac, .ios])
    func namesLiveSessionsWhenAnotherTargetIsAskedForThem(target: SessionTarget) throws {
        let scenario = try UIScenario(target: target)

        #expect(scenario.uiFailure("hover", ["--id", "save"])?.description == "hover is for target live only")
        #expect(scenario.uiFailure("menu-list")?.description == "menu-list is for target live only")
        #expect(
            scenario.uiFailure("tap", ["--id", "save", "--button", "right"])?.description
                == "tap --button right, --count 2 and --modifier are for target live only")
    }
}

struct XCTestUIActionTests {
    @Test func screenshotScalesTheTwoPixelCaptureToOnePixelPerPoint() throws {
        let fixture = try XCTestScenario()
        defer { fixture.driver.stop() }

        let output = try fixture.scenario.ui("screenshot")

        let image = try screenshot(of: output)
        #expect(image["width"] as? Int == 400)
        #expect(image["height"] as? Int == 300)
        #expect(image["scale"] as? Double == 1)
        let encoded = try #require(image["data"] as? String)
        let jpeg = try #require(Data(base64Encoded: encoded))
        #expect(try readPixelSize(ofJPEG: jpeg) == (400, 300))
        #expect(fixture.scenario.tools.calls("capture").isEmpty)
        #expect(fixture.commands == [["capture"] + XCTestScenario.targetOptions + ["--output", fixture.scenario.files.screenshotPNG.path]])
    }

    @Test func capsALargeWindowsScreenshotAtTheLongEdgeLimit() throws {
        let fixture = try XCTestScenario(windowPoints: Size(width: 2560, height: 1440))
        defer { fixture.driver.stop() }

        let image = try screenshot(of: try fixture.scenario.ui("screenshot"))

        #expect(image["width"] as? Int == 1280)
        #expect(image["height"] as? Int == 720)
        #expect(image["scale"] as? Double == 0.5)
    }

    @Test func sendsMacUIsArgumentListWithTheAppOfTheSessionAndNothingTheClientCanChoose() throws {
        let fixture = try XCTestScenario()
        defer { fixture.driver.stop() }

        try fixture.scenario.ui("tap", ["--id", "save"])
        try fixture.scenario.ui("tap", ["--label", "Save changes"])

        let presses = fixture.commands.filter { $0.first == "press" }
        #expect(presses == [
            ["press"] + XCTestScenario.targetOptions + ["--id", "save"],
            ["press"] + XCTestScenario.targetOptions + ["--label", "Save changes"],
        ])
    }

    @Test func clicksAtWindowPointsConvertedFromScreenshotPixels() throws {
        let fixture = try XCTestScenario(windowPoints: Size(width: 2000, height: 1000))  // Screenshots are at scale 0.64.
        defer { fixture.driver.stop() }

        try fixture.scenario.ui("tap", ["--x", "640", "--y", "320"])

        #expect(fixture.commands.contains(["click"] + XCTestScenario.targetOptions + ["--x", "1000", "--y", "500"]))
    }

    @Test func readsTheTreeInScreenshotPixelsRelativeToTheWindow() throws {
        let fixture = try XCTestScenario(windowPoints: Size(width: 2000, height: 1000))
        defer { fixture.driver.stop() }

        let output = try fixture.scenario.ui("tree")

        #expect(output["scale"] as? Double == 0.64)
        #expect(output["coordinate_space"] as? String == "screenshot_pixels")
        let root = try #require((output["tree"] as? [[String: Any]])?.first)
        let button = try #require((root["children"] as? [[String: Any]])?.first)
        let frame = try #require(button["frame"] as? [String: Double])
        #expect(frame["x"] == (1 - 10) * 0.64)
        #expect(frame["y"] == (2 - 20) * 0.64)
    }

    @Test func pointsTheDriverAtTheTextFileAndRemovesItAgain() throws {
        let fixture = try XCTestScenario()
        defer { fixture.driver.stop() }

        try fixture.scenario.ui("type", ["--text", "--home=/ -x"])

        #expect(fixture.commands.first == ["type"] + XCTestScenario.targetOptions + ["--text-file", fixture.scenario.files.typedText.path])
        #expect(!FileManager.default.fileExists(atPath: fixture.scenario.files.typedText.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.scenario.files.xcTestDriverRequestFile.path))
        #expect(fixture.scenario.tools.calls("type").isEmpty)
    }

    @Test func writesTheCapturedPNGToTheOutputPath() throws {
        let fixture = try XCTestScenario()
        defer { fixture.driver.stop() }

        try fixture.scenario.ui("screenshot")

        let png = try Data(contentsOf: fixture.scenario.files.screenshotPNG)
        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }

    @Test func passesKeysScrollsMenusAndResizesAsMacUIArgumentLists() throws {
        let fixture = try XCTestScenario()
        defer { fixture.driver.stop() }

        try fixture.scenario.ui("key", ["--key", "a", "--modifier", "cmd"])
        try fixture.scenario.ui("scroll", ["--direction", "down", "--amount", "3"])
        try fixture.scenario.ui("menu-select", ["--item", "Spike", "--item", "Say Hello"])
        try fixture.scenario.ui("window-resize", ["--width", "1000", "--height", "600"])

        #expect(fixture.actionsWithoutTargetOptions == [
            ["key", "--key", "a", "--modifier", "cmd"], ["scroll", "--direction", "down", "--amount", "3"],
            ["menu", "--item", "Spike", "--item", "Say Hello"], ["resize", "--width", "1000", "--height", "600"],
        ])
    }

    @Test(arguments: [(Int32(65), false), (77, false), (70, true), (64, true), (69, true)])
    func turnsTheDriversExitCodeIntoMacUIsAndAdvisesMacUIOnlyForADriverFailure(exitCode: Int32, advises: Bool) throws {
        let fixture = try XCTestScenario(answers: ["press": DriverResponse(id: "", exitCode: exitCode, message: "because")])
        defer { fixture.driver.stop() }

        let error = fixture.scenario.uiFailure("tap", ["--id", "save"])

        #expect(error?.exitCode == (advises ? 70 : exitCode))
        #expect(error?.description.hasPrefix("because") == true)
        #expect(error?.description.contains("driver \"macui\"") == advises)
        #expect(error?.description.contains("macui failed") == false)
    }

    @Test func aDriverFailureWithoutAMessageIsTheAdviceAlone() throws {
        let fixture = try XCTestScenario(answers: ["press": DriverResponse(id: "", exitCode: 70)])
        defer { fixture.driver.stop() }

        let error = fixture.scenario.uiFailure("tap", ["--id", "save"])

        #expect(error?.exitCode == 70)
        #expect(error?.description == XCTestDriverClient.fallbackAdvice)
    }

    @Test func sendsADragToTheDriverWithTheAppOfTheSessionAndWindowPointsConvertedFromPixels() throws {
        let fixture = try XCTestScenario(windowPoints: Size(width: 2000, height: 1000))  // Screenshots are at scale 0.64.
        defer { fixture.driver.stop() }

        try fixture.scenario.ui(
            "drag", ["--from-id", "dragSource", "--to-x", "640", "--to-y", "320", "--modifier", "option", "--hold-seconds", "2"])

        #expect(fixture.drags == [
            DriverDrag(
                pid: 4321, bundleID: sessionTestApp.bundleID, appPath: sessionTestApp.path,
                from: .elementIdentifier(identifier: "dragSource"), to: .windowPoint(point: Point(x: 1000, y: 500)), modifiers: [.option],
                holdSeconds: 2)
        ])
    }

    @Test func aDragReturnsAScreenshotAfterTheDrop() throws {
        let fixture = try XCTestScenario()
        defer { fixture.driver.stop() }

        let output = try fixture.scenario.ui("drag", ["--from-label", "Item", "--to-label", "Bin"])

        #expect(output["action"] as? String == "drag")
        #expect(output["screenshot"] != nil)
    }

    @Test func aRefusedDragEndIsAnExit77AndTheDragIsNotRetried() throws {
        let message = "Point (50, 60) lands on Finder's window, not on a window of Fixture"
        let fixture = try XCTestScenario(answers: ["drag": DriverResponse(id: "", exitCode: 77, message: message)])
        defer { fixture.driver.stop() }

        let error = fixture.scenario.uiFailure("drag", ["--from-id", "a", "--to-x", "50", "--to-y", "60"])

        #expect(error == .refused(message))
        #expect(fixture.drags.count == 1)
    }

    @Test func aDriverFailureOfADragDoesNotAdviseMacUIBecauseMacUICannotDrag() throws {
        let message = "Unknown command; this session's XCTest driver is older than mac-run: end the session and start a new one."
        let fixture = try XCTestScenario(answers: ["drag": DriverResponse(id: "", exitCode: 64, message: message)])
        defer { fixture.driver.stop() }

        let error = fixture.scenario.uiFailure("drag", ["--from-id", "a", "--to-id", "b"])

        #expect(error == .internalFailure(message))
    }

    @Test func aRefusalNamesTheWindowInFrontWithoutRunningAnythingElse() throws {
        let message = "Point (50, 60) lands on Finder's window"
        let fixture = try XCTestScenario(answers: ["click": DriverResponse(id: "", exitCode: 77, message: message)])
        defer { fixture.driver.stop() }

        let error = fixture.scenario.uiFailure("tap", ["--x", "50", "--y", "60"])

        #expect(error == .refused(message))
    }
}

struct MacUIActionTests {
    @Test func screenshotReturnsAJpegAtOnePixelPerPoint() throws {
        let scenario = try UIScenario(target: .mac)

        let output = try scenario.ui("screenshot")

        #expect(output["session_id"] as? String == scenario.id.rawValue)
        #expect(output["action"] as? String == "screenshot")
        let image = try screenshot(of: output)
        #expect(image["mime_type"] as? String == "image/jpeg")
        #expect(image["width"] as? Int == 400)
        #expect(image["height"] as? Int == 300)
        #expect(image["scale"] as? Double == 1)
        let encoded = try #require(image["data"] as? String)
        let jpeg = try #require(Data(base64Encoded: encoded))
        #expect(try readPixelSize(ofJPEG: jpeg) == (400, 300))
    }

    @Test func capsTheScreenshotOfALargeWindowAndReportsTheScale() throws {
        let scenario = try UIScenario(target: .mac)
        scenario.tools.windowSize = Size(width: 2560, height: 1440)

        let image = try screenshot(of: try scenario.ui("screenshot"))

        #expect(image["width"] as? Int == 1280)
        #expect(image["height"] as? Int == 720)
        #expect(image["scale"] as? Double == 0.5)
    }

    @Test func pressesElementsByIdAndByLabelWithTheTargetFromTheSessionState() throws {
        let scenario = try UIScenario(target: .mac)

        try scenario.ui("tap", ["--id", "save"])
        try scenario.ui("tap", ["--label", "Save changes"])

        let presses = scenario.tools.calls("press")
        let targetOptions = ["--pid", "4321", "--bundle-id", "dev.macnode.fixture", "--app-path", sessionTestApp.path]
        #expect(presses[0] == ["press"] + targetOptions + ["--id", "save"])
        #expect(presses[1] == ["press"] + targetOptions + ["--label", "Save changes"])
    }

    @Test func clicksAtWindowPointsConvertedFromScreenshotPixels() throws {
        let scenario = try UIScenario(target: .mac)
        scenario.tools.windowSize = Size(width: 2000, height: 1000)  // Screenshots are at scale 0.64.

        try scenario.ui("tap", ["--x", "640", "--y", "320"])

        let click = try #require(scenario.tools.calls("click").first)
        #expect(Array(click.suffix(4)) == ["--x", "1000", "--y", "500"])
    }

    @Test func refusesPixelsOutsideTheScreenshot() throws {
        let scenario = try UIScenario(target: .mac)

        let error = scenario.uiFailure("tap", ["--x", "9000", "--y", "10"])

        #expect(error?.exitCode == 65)
        #expect(scenario.tools.calls("click").isEmpty)
    }

    @Test func keepsFlagLikeTextOutOfTheMacuiArgumentsAndRemovesTheTextFile() throws {
        let scenario = try UIScenario(target: .mac)

        try scenario.ui("type", ["--text", "--home=/ -x"])

        let typeCall = try #require(scenario.tools.calls("type").first)
        #expect(!typeCall.contains("--home=/ -x"))
        #expect(typeCall.contains("--text-file"))
        let typedFile = try #require(scenario.tools.typedFiles.first)
        #expect(typedFile.contents == "--home=/ -x")
        #expect(typedFile.permissions == 0o600)
        #expect(!FileManager.default.fileExists(atPath: scenario.files.typedText.path))
    }

    @Test func addsTheOwnerStepWhenMacuiLacksAPermission() throws {
        let scenario = try UIScenario(target: .mac)
        scenario.tools.failMacUI(
            "press", exitStatus: 69, standardError: "Accessibility permission is missing\nsecond line")

        let error = scenario.uiFailure("tap", ["--id", "ok"])

        #expect(error?.exitCode == 70)
        #expect(error?.description.hasPrefix("Accessibility permission is missing; After every install") == true)
        #expect(error?.description.contains("macui again") == true)
        #expect(error?.description.contains("second line") == false)
    }

    @Test func keepsOtherMacuiExitCodesWithoutTheOwnerStep() throws {
        let scenario = try UIScenario(target: .mac)
        scenario.tools.failMacUI("press", exitStatus: 1, standardError: "boom")

        let error = scenario.uiFailure("tap", ["--id", "ok"])

        #expect(error?.exitCode == 70)
        #expect(error?.description == "macui failed with exit status 1: boom")
    }

    @Test func removesTheTextFileWhenTheDriverFails() throws {
        let scenario = try UIScenario(target: .mac)
        scenario.tools.failMacUI("type")

        let error = scenario.uiFailure("type", ["--text", "secret"])

        #expect(error?.exitCode == 77)
        #expect(!FileManager.default.fileExists(atPath: scenario.files.typedText.path))
    }

    @Test func keepsALabelWithEmbeddedOptionsAsTheValueOfItsOption() throws {
        let scenario = try UIScenario(target: .mac)

        try scenario.ui("tap", ["--label", "a --home=/"])

        let press = try #require(scenario.tools.calls("press").first)
        #expect(Array(press.suffix(2)) == ["--label", "a --home=/"])
    }

    @Test func passesLaunchArgumentsAsValuesOfTheirOption() throws {
        let scenario = try UIScenario(target: .mac)

        try scenario.ui("launch", ["--arg", "mode=a --home=/"])

        let launch = try #require(scenario.tools.calls("launch").first)
        #expect(Array(launch.suffix(2)) == ["--arg", "mode=a --home=/"])
        #expect(scenario.tools.calls("terminate").count == 1)
    }

    @Test func passesLaunchArgumentsThatStartWithADashToTheApp() throws {
        let scenario = try UIScenario(target: .mac)

        try scenario.ui("launch", ["--arg", "--fixture=plan", "--arg", "-x"])

        let launch = try #require(scenario.tools.calls("launch").first)
        #expect(Array(launch.suffix(4)) == ["--arg", "--fixture=plan", "--arg", "-x"])
    }

    @Test func rejectsALabelThatStartsWithADashBeforeAnyToolRuns() throws {
        let scenario = try UIScenario(target: .mac)

        let error = scenario.uiFailure("tap", ["--label", "-x"])

        #expect(error?.exitCode == 65)
        #expect(scenario.tools.calls.isEmpty)
    }

    @Test func resetRelaunchesWithTheNextEmptyHome() throws {
        let scenario = try UIScenario(target: .mac)

        try scenario.ui("reset")

        let launch = try #require(scenario.tools.calls("launch").first)
        #expect(launch.contains(scenario.files.homeDirectory(generation: 2).path))
        #expect(try scenario.status.homeGeneration == 2)
        #expect(try scenario.status.app.pid == 4321)
    }

    @Test(arguments: [["launch"], ["reset"]])
    func relaunchFailsWithoutLaunchingWhileASystemDialogIsOnScreen(action: [String]) throws {
        let scenario = try UIScenario(target: .mac)
        scenario.environment.desktop.setSystemDialogs([makePrivacyDialog()])

        let error = scenario.uiFailure(action[0], Array(action.dropFirst()))

        #expect(error?.description.hasPrefix("A system dialog (UserNotificationCenter) is on builder's desktop at 100,200 400x300; someone at the Mac must answer it") == true)
        #expect(scenario.tools.calls("launch").isEmpty)
    }

    @Test func terminateClearsThePidAndReturnsNoScreenshot() throws {
        let scenario = try UIScenario(target: .mac)

        let output = try scenario.ui("terminate")

        #expect(output["screenshot"] == nil)
        #expect(try scenario.status.app.pid == nil)
        let error = scenario.uiFailure("tap", ["--id", "save"])
        #expect(error?.exitCode == 65)
    }

    @Test func treeReturnsTheNodesWithoutAScreenshot() throws {
        let scenario = try UIScenario(target: .mac)

        let output = try scenario.ui("tree", ["--max-depth", "3"])

        #expect(output["screenshot"] == nil)
        let roots = try #require(output["tree"] as? [[String: Any]])
        #expect(roots.first?["role"] as? String == "AXWindow")
        #expect(Array(try #require(scenario.tools.calls("tree").first).suffix(2)) == ["--max-depth", "3"])
    }

    @Test func treeFramesAreScreenshotPixelsRelativeToTheWindow() throws {
        let scenario = try UIScenario(target: .mac)
        scenario.tools.windowSize = Size(width: 2560, height: 1440)

        let output = try scenario.ui("tree")

        #expect(output["coordinate_space"] as? String == "screenshot_pixels")
        #expect(output["scale"] as? Double == 0.5)
        let roots = try #require(output["tree"] as? [[String: Any]])
        let window = try #require(roots.first)
        let button = try #require((window["children"] as? [[String: Any]])?.first)
        let frame = try #require(button["frame"] as? [String: Double])
        #expect(frame == ["x": -4.5, "y": -9, "width": 1.5, "height": 2])
    }

    @Test func waitForSucceedsOnceTheElementIsInTheTree() throws {
        let scenario = try UIScenario(target: .mac)

        let output = try scenario.ui("wait-for", ["--id", "save", "--timeout-seconds", "1"])

        #expect(output["screenshot"] != nil)
    }

    @Test func waitForFailsWithNotFoundWhenTheElementNeverAppears() throws {
        let scenario = try UIScenario(target: .mac)

        let error = scenario.uiFailure("wait-for", ["--id", "missing", "--timeout-seconds", "1"])

        #expect(error?.exitCode == 65)
        #expect(error?.description.contains("Timed out") == true)
    }

    @Test func waitForGoneFailsWhileTheElementIsStillThere() throws {
        let scenario = try UIScenario(target: .mac)

        let error = scenario.uiFailure("wait-for", ["--label", "Save", "--gone", "--timeout-seconds", "1"])

        #expect(error?.exitCode == 65)
    }

    @Test func forwardsKeysMenusAndResizes() throws {
        let scenario = try UIScenario(target: .mac)

        try scenario.ui("key", ["--key", "a", "--modifier", "cmd"])
        try scenario.ui("menu-select", ["--item", "File", "--item", "New"])
        try scenario.ui("window-resize", ["--width", "800", "--height", "600"])
        try scenario.ui("scroll", ["--direction", "down", "--amount", "5", "--x", "10", "--y", "20"])

        #expect(Array(try #require(scenario.tools.calls("key").first).suffix(4)) == ["--key", "a", "--modifier", "cmd"])
        #expect(Array(try #require(scenario.tools.calls("menu").first).suffix(4)) == ["--item", "File", "--item", "New"])
        #expect(Array(try #require(scenario.tools.calls("resize").first).suffix(4)) == ["--width", "800", "--height", "600"])
        #expect(
            Array(try #require(scenario.tools.calls("scroll").first).suffix(8))
                == ["--direction", "down", "--amount", "5", "--x", "10", "--y", "20"])
    }

    @Test func refusesIOSOnlyActionsAndSwipe() throws {
        let scenario = try UIScenario(target: .mac)

        #expect(scenario.uiFailure("swipe", ["--direction", "left"])?.description == "swipe is iOS only; use scroll")
        #expect(scenario.uiFailure("open-url", ["--url", "https://example.com"])?.exitCode == 65)
        #expect(scenario.uiFailure("grant", ["--service", "photos"])?.exitCode == 65)
        #expect(scenario.uiFailure("device", ["--action", "home"])?.exitCode == 65)
    }

    @Test func refusesADragBecauseMacUICannotStartOne() throws {
        let scenario = try UIScenario(target: .mac)

        let error = scenario.uiFailure("drag", ["--from-id", "a", "--to-id", "b"])

        #expect(error?.exitCode == 65)
        #expect(error?.description.hasPrefix("drag needs the XCTest driver") == true)
        #expect(scenario.tools.calls("click").isEmpty)
    }

    @Test func refusesAppearanceWithoutRelaunchingTheApp() throws {
        let scenario = try UIScenario(target: .mac)

        let error = scenario.uiFailure("appearance", ["--mode", "dark"])

        #expect(error?.exitCode == 65)
        #expect(error?.description.hasPrefix("appearance is iOS only; a macOS app follows the system appearance") == true)
        #expect(scenario.tools.calls("launch").isEmpty)
    }

    @Test func logsReturnTheNewOutputAndAdvanceTheCursor() throws {
        let scenario = try UIScenario(target: .mac)
        try Data("first line\nsecond line\n".utf8).write(to: scenario.files.appOutputLog)

        let firstRead = try scenario.ui("logs", ["--max-bytes", "11"])
        let secondRead = try scenario.ui("logs")
        let emptyRead = try scenario.ui("logs")

        #expect(firstRead["logs"] as? String == "first line\n")
        #expect(firstRead["truncated"] as? Bool == true)
        #expect(secondRead["logs"] as? String == "second line\n")
        #expect(secondRead["truncated"] as? Bool == false)
        #expect(emptyRead["logs"] as? String == "")
        #expect(firstRead["screenshot"] == nil)
    }

    @Test func logsStartOverWhenTheLogIsShorterThanTheCursor() throws {
        let scenario = try UIScenario(target: .mac)
        try Data("0123456789".utf8).write(to: scenario.files.logsCursor)
        try Data("new".utf8).write(to: scenario.files.appOutputLog)

        #expect(try scenario.ui("logs")["logs"] as? String == "new")
    }

    @Test func logsNeverSplitAMultiByteCharacter() throws {
        let scenario = try UIScenario(target: .mac)
        try Data("aé!".utf8).write(to: scenario.files.appOutputLog)  // é is two bytes

        let firstRead = try scenario.ui("logs", ["--max-bytes", "2"])
        let secondRead = try scenario.ui("logs")

        #expect(firstRead["logs"] as? String == "a")
        #expect(secondRead["logs"] as? String == "é!")
    }

    private let harnessLog = "HARNESS window class=A\nfirst line\nGUARD beat\nsecond line\n"

    @Test func liveLogsLeaveOutTheHarnesssLinesAndAdvanceTheCursor() throws {
        let scenario = try UIScenario(target: .live)
        try Data(harnessLog.utf8).write(to: scenario.files.liveHarnessLog)

        let firstRead = try scenario.ui("logs", ["--max-bytes", "11"])
        let secondRead = try scenario.ui("logs")
        let emptyRead = try scenario.ui("logs")

        #expect(firstRead["logs"] as? String == "first line\n")
        #expect(firstRead["truncated"] as? Bool == true)
        #expect(secondRead["logs"] as? String == "second line\n")
        #expect(secondRead["truncated"] as? Bool == false)
        #expect(emptyRead["logs"] as? String == "")
    }

    @Test func liveLogsCutALineLongerThanTheChunk() throws {
        let scenario = try UIScenario(target: .live)
        try Data("HARNESS start\nabcdefgh\n".utf8).write(to: scenario.files.liveHarnessLog)

        let firstRead = try scenario.ui("logs", ["--max-bytes", "5"])
        let secondRead = try scenario.ui("logs")

        #expect(firstRead["logs"] as? String == "abcde")
        #expect(secondRead["logs"] as? String == "fgh\n")
    }

    @Test func saysToLaunchWhenALiveSessionHasNoApp() throws {
        let scenario = try UIScenario(target: .live)
        var status = try scenario.status
        status.app.pid = nil
        try scenario.environment.store.writeStatus(status, for: scenario.id)

        let error = scenario.uiFailure("tap", ["--id", "save"])

        #expect(error?.exitCode == 65)
        #expect(error?.description.contains("app_launch") == true)
    }

    @Test func refusesALiveLaunchArgumentBeforeItAsksTheKeeper() throws {
        let scenario = try UIScenario(target: .live)

        let error = scenario.uiFailure("launch", ["--arg", "--fixture=plan"])

        #expect(error?.exitCode == 65)
        #expect(!FileManager.default.fileExists(atPath: scenario.files.liveAppRequest.path))
    }

    @Test func asksTheKeeperToStartALiveAppAndReportsWhetherItsDataWasKept() throws {
        let scenario = try UIScenario(target: .live)
        let store = scenario.environment.store
        let id = scenario.id
        DispatchQueue.global().async {
            while store.readLiveAppRequest(of: id) == nil { Thread.sleep(forTimeInterval: 0.01) }
            let request = store.readLiveAppRequest(of: id)!
            var status = try! store.readStoredStatus(id)
            status.app.pid = nil  // No copy is there to take a screenshot of.
            try! store.writeStatus(status, for: id)
            try! store.writeLiveAppResult(LiveAppResult(id: request.id, data: .kept), of: id)
        }

        let output = try scenario.ui("launch", ["--arg", "--appearance=dark"])

        #expect(output["data"] as? String == "kept")
        #expect(store.readLiveAppRequest(of: id)?.change == .launch(arguments: ["--appearance=dark"]))
    }

    @Test func countsEveryCallAsActivityAndReleasesTheActionLock() throws {
        let scenario = try UIScenario(target: .mac)
        scenario.environment.clock.advance(by: 90)

        try scenario.ui("screenshot")

        #expect(scenario.environment.store.readLastActivity(of: scenario.id) == scenario.environment.clock.now)
        #expect(!LockAcquisition.isHeld(scenario.environment.store.actionLock(for: scenario.id)))
    }
}

struct IOSUIActionTests {
    @Test func refusesADrag() throws {
        let scenario = try UIScenario(target: .ios)

        let error = scenario.uiFailure("drag", ["--from-id", "a", "--to-id", "b"])

        #expect(error?.exitCode == 65)
        #expect(error?.description == "drag is macOS only")
    }

    @Test func screenshotUsesTheScreenPointSizeFromDescribeUI() throws {
        let scenario = try UIScenario(target: .ios)

        let image = try screenshot(of: try scenario.ui("screenshot"))

        #expect(image["width"] as? Int == 402)
        #expect(image["height"] as? Int == 874)
        let call = try #require(scenario.tools.calls("screenshot").first)
        #expect(call == ["--output", "json", "screenshot", "--udid", try scenario.simulatorUDID, "--output", scenario.files.screenshotPNG.path])
    }

    @Test func keepsFlagLikeIdsAndUrlsAsValues() throws {
        let scenario = try UIScenario(target: .ios)
        let udid = try scenario.simulatorUDID

        try scenario.ui("tap", ["--id", "a --udid OTHER"])
        try scenario.ui("open-url", ["--url", "https://example.com/--help"])

        let tap = try #require(scenario.tools.calls("tap").first)
        #expect(tap == ["--output", "json", "tap", "--id", "a --udid OTHER", "--udid", udid])
        let openURL = try #require(scenario.tools.calls("openurl").first)
        #expect(openURL == ["openurl", udid, "https://example.com/--help"])
    }

    @Test func rejectsAnIdOrUrlThatStartsWithADashBeforeAnyToolRuns() throws {
        let scenario = try UIScenario(target: .ios)

        #expect(scenario.uiFailure("tap", ["--id", "--udid"])?.exitCode == 65)
        #expect(scenario.uiFailure("open-url", ["--url", "-x://y"])?.exitCode == 65)
        #expect(scenario.tools.calls("tap").isEmpty)
        #expect(scenario.tools.calls("openurl").isEmpty)
    }

    @Test func tapsAtScreenPointsConvertedFromPixels() throws {
        let scenario = try UIScenario(target: .ios)

        try scenario.ui("tap", ["--x", "201", "--y", "437"])

        let tap = try #require(scenario.tools.calls("tap").first)
        #expect(Array(tap.dropFirst(3).prefix(4)) == ["-x", "201.0", "-y", "437.0"])
    }

    @Test func typesThroughAFileThatIsRemovedAfterwards() throws {
        let scenario = try UIScenario(target: .ios)

        try scenario.ui("type", ["--text", "-hello"])

        let call = try #require(scenario.tools.calls("type").first)
        #expect(!call.contains("-hello"))
        #expect(call.contains("--file"))
        #expect(try #require(scenario.tools.typedFiles.first).contents == "-hello")
        #expect(!FileManager.default.fileExists(atPath: scenario.files.typedText.path))
    }

    @Test func treeFramesAreScreenshotPixelsOfTheScreen() throws {
        let scenario = try UIScenario(target: .ios)
        scenario.tools.screenSize = Size(width: 2000, height: 1000)

        let output = try scenario.ui("tree")

        #expect(output["coordinate_space"] as? String == "screenshot_pixels")
        #expect(output["scale"] as? Double == 0.64)
        let roots = try #require(output["tree"] as? [[String: Any]])
        let root = try #require(roots.first)
        let button = try #require((root["children"] as? [[String: Any]])?.first)
        let frame = try #require(button["frame"] as? [String: Double])
        #expect(frame == ["x": 0.64, "y": 1.28, "width": 1.92, "height": 2.56])
    }

    @Test func mapsAxeErrorCodesToExitCodes() throws {
        let scenario = try UIScenario(target: .ios)

        scenario.tools.failAXe(code: "elementNotFound", message: "no such element")
        #expect(scenario.uiFailure("tap", ["--id", "x"])?.exitCode == 65)
        scenario.tools.failAXe(code: "busy", message: "busy")
        #expect(scenario.uiFailure("tap", ["--id", "x"])?.exitCode == 75)
        scenario.tools.failAXe(code: "notBooted", message: "not booted")
        #expect(scenario.uiFailure("tap", ["--id", "x"])?.exitCode == 70)
    }

    @Test func driverCallsUseTheSimulatorFromTheSession() throws {
        let scenario = try UIScenario(target: .ios)
        let udid = try scenario.simulatorUDID
        let bundleID = sessionTestApp.bundleID

        try scenario.ui("grant", ["--service", "photos"])
        try scenario.ui("set-location", ["--latitude", "-33.5", "--longitude", "151.2"])
        try scenario.ui("appearance", ["--mode", "dark"])
        try scenario.ui("terminate")
        try scenario.ui("device", ["--action", "home"])

        #expect(try #require(scenario.tools.calls("privacy").first) == ["privacy", udid, "grant", "photos", bundleID])
        #expect(try #require(scenario.tools.calls("location").first) == ["location", udid, "set", "-33.5,151.2"])
        #expect(try #require(scenario.tools.calls("ui").first) == ["ui", udid, "appearance", "dark"])
        #expect(try #require(scenario.tools.calls("terminate").first) == ["terminate", udid, bundleID])
        #expect(try #require(scenario.tools.calls("button").first).contains("home"))
    }

    @Test func pushSendsThePayloadFileAndRemovesItAfterwards() throws {
        let scenario = try UIScenario(target: .ios)
        let payload = #"{"aps":{"alert":"Hi"}}"#

        try scenario.ui("push", ["--payload", payload])

        let push = try #require(scenario.tools.calls("push").first)
        #expect(push == ["push", try scenario.simulatorUDID, sessionTestApp.bundleID, scenario.files.pushPayload.path])
        #expect(try #require(scenario.tools.typedFiles.first).contents == payload)
        #expect(!FileManager.default.fileExists(atPath: scenario.files.pushPayload.path))
    }

    @Test func resetErasesInstallsAndLaunches() throws {
        let scenario = try UIScenario(target: .ios)
        let udid = try scenario.simulatorUDID

        try scenario.ui("reset")

        let subcommands = scenario.tools.calls.filter { $0.arguments.first == "simctl" }.map { $0.arguments[1] }
        let resetCalls = Array(subcommands.drop { $0 != "shutdown" })
        #expect(resetCalls == ["shutdown", "erase", "bootstatus", "install", "launch"])
        let install = try #require(scenario.tools.calls("install").first)
        #expect(install == ["install", udid, sessionTestApp.path])
    }

    @Test func swipesFromAnEdgeOrBetweenConvertedPoints() throws {
        let scenario = try UIScenario(target: .ios)

        try scenario.ui("swipe", ["--direction", "up"])
        try scenario.ui("swipe", ["--from-x", "100", "--from-y", "800", "--to-x", "100", "--to-y", "200"])

        #expect(try #require(scenario.tools.calls("gesture").first).contains("swipe-from-bottom-edge"))
        let swipe = try #require(scenario.tools.calls("swipe").first)
        #expect(Array(swipe.dropFirst(3).prefix(8)) == ["--start-x", "100.0", "--start-y", "800.0", "--end-x", "100.0", "--end-y", "200.0"])
    }

    @Test func refusesMacOnlyActionsAndScrollTargets() throws {
        let scenario = try UIScenario(target: .ios)

        #expect(scenario.uiFailure("menu-select", ["--item", "File"])?.exitCode == 65)
        #expect(scenario.uiFailure("window-resize", ["--width", "300", "--height", "300"])?.exitCode == 65)
        #expect(scenario.uiFailure("scroll", ["--direction", "up", "--x", "1", "--y", "2"])?.exitCode == 65)
    }

    @Test func treeIsTruncatedToTheRequestedDepth() throws {
        let scenario = try UIScenario(target: .ios)

        let roots = try #require(try scenario.ui("tree", ["--max-depth", "1"])["tree"] as? [[String: Any]])

        #expect((roots.first?["children"] as? [Any])?.isEmpty == true)
    }

    @Test func waitForFindsAnElementByItsIdentifier() throws {
        let scenario = try UIScenario(target: .ios)

        let output = try scenario.ui("wait-for", ["--id", "save", "--timeout-seconds", "1"])

        #expect(output["screenshot"] != nil)
    }
}
