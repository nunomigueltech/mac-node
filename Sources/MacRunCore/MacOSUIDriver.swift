import Foundation
import UICore
import XCDriverCore

/// Acts on the app of a macOS session. The app's lifecycle, the geometry of screenshots and the waiting are
/// the same for both drivers; `commands` runs the commands on the app, through the XCTest driver or `macui`,
/// and both refuse anything outside that app. The pid, bundle id and app path come from the session's state,
/// never from the client.
struct MacOSUIDriver: UIDriver {
    static let toolTimeoutSeconds: TimeInterval = 20

    let appControl: AppControl
    let files: SessionFiles
    let commands: any MacAppCommandRunning
    private(set) var status: SessionStatus

    init(appControl: AppControl, files: SessionFiles, commands: any MacAppCommandRunning, status: SessionStatus) {
        self.appControl = appControl
        self.files = files
        self.commands = commands
        self.status = status
    }

    mutating func perform(_ operation: UIOperation) throws -> UIResult {
        switch operation {
        case .launch(let arguments, _): try restartApp(arguments: arguments)
        case .terminate: try stopApp()
        case .reset: try resetApp()
        case .screenshot: break
        case .tree(let maxDepth): return try readTreeInScreenshotPixels(maxDepth: maxDepth)
        case .logs(let maxBytes): return UIResult(logs: try readLogs(maxBytes: maxBytes))
        case .tap(let target, .left, 1, []): try tap(target)
        case .tap(let target, let button, let count, let modifiers):
            try commands.click(at: try endpoint(of: target), button: button, count: count, modifiers: modifiers)
        case .hover(let target): try commands.hover(at: try endpoint(of: target))
        case .menuList(let path): return UIResult(menu: try commands.listMenu(path: path))
        case .audit: return try auditInScreenshotPixels()
        case .type(let text): try type(text)
        case .key(let key, let modifiers):
            try run("key", ["--key", key.name] + modifiers.flatMap { ["--modifier", $0.rawValue] })
        case .drag(let from, let to, let modifiers, let holdSeconds):
            try drag(from: from, to: to, modifiers: modifiers, holdSeconds: holdSeconds)
        case .scroll(let direction, let amount, let pixel): try scroll(direction, amount: amount, at: pixel)
        case .waitFor(let query, let timeoutSeconds, let toBeGone):
            try waitForElement(query, toBeGone: toBeGone, timeoutSeconds: timeoutSeconds) {
                try readTree(maxDepth: nil).tree ?? []
            }
        case .menuSelect(let items):
            try run("menu", items.flatMap { ["--item", $0] })
        case .windowResize(let width, let height):
            try run("resize", ["--width", String(width), "--height", String(height)])
        case .appearance(let mode):
            // Saved first: the copy sets the look before it replies, so a failed call can leave it in that look.
            try files.writeSystemAppearance(mode)
            try commands.setAppearance(mode)
        case .swipe, .openURL, .setLocation, .push, .grant, .device:
            preconditionFailure("\(operation) is not supported on macOS and was refused before the driver")
        }
        return UIResult()
    }

    /// A live app is a child of the session keeper, so its output is in the harness's log.
    private func readLogs(maxBytes: Int) throws -> AppLogChunk {
        status.target == .live
            ? try readAppLogs(maxBytes: maxBytes, from: files.liveHarnessLog, isHarnessLog: true)
            : try readAppLogs(maxBytes: maxBytes, from: files.appOutputLog)
    }

    func captureScreenshot() throws -> UIScreenshot? {
        guard status.app.pid != nil else { return nil }
        let capture = try captureWindow()
        var screenshot = try UIScreenshot.encode(pngAt: files.screenshotPNG, pointSize: capture.windowSize)
        screenshot.cursor = capture.cursor
        return screenshot
    }

    // MARK: The app

    /// A recorded process that macui no longer recognises as the app (it exited, or its pid was reused)
    /// is left alone: macui refuses to touch it, and there is nothing of ours left to stop.
    private mutating func stopApp() throws {
        do {
            try appControl.terminateMacApp(status.app)
        } catch CommandLineError.refused {
            // Not the app of this session any more.
        }
        status.app.pid = nil
    }

    private mutating func restartApp(arguments: [String]) throws {
        try stopApp()
        try startApp(arguments: arguments, homeGeneration: status.homeGeneration ?? 1)
    }

    /// A fresh, empty app data directory.
    private mutating func resetApp() throws {
        try stopApp()
        try startApp(arguments: [], homeGeneration: (status.homeGeneration ?? 1) + 1)
    }

    private mutating func startApp(arguments: [String], homeGeneration: Int) throws {
        status.app.pid = try appControl.launchMacApp(
            status.app, homeDirectory: files.homeDirectory(generation: homeGeneration),
            outputLog: files.appOutputLog, arguments: arguments,
            log: files.appendToLog)
        status.homeGeneration = homeGeneration
    }

    // MARK: Input

    private func tap(_ target: UITarget) throws {
        switch target {
        case .element(.identifier(let identifier)): try run("press", ["--id", identifier])
        case .element(.label(let label)): try run("press", ["--label", label])
        case .pixel(let point): try click(at: point)
        }
    }

    private func click(at pixel: PixelPoint) throws {
        let point = try windowPoint(of: pixel)
        try run("click", ["--x", String(point.x), "--y", String(point.y)])
    }

    private func drag(from: UITarget, to: UITarget, modifiers: [Modifier], holdSeconds: Double) throws {
        try commands.drag(
            DriverDrag(
                pid: try appControl.runningPID(of: status.app), bundleID: status.app.bundleID, appPath: status.app.path,
                from: try endpoint(of: from), to: try endpoint(of: to), modifiers: modifiers,
                holdSeconds: holdSeconds))
    }

    private func endpoint(of target: UITarget) throws -> DragEndpoint {
        switch target {
        case .element(.identifier(let identifier)): return .elementIdentifier(identifier: identifier)
        case .element(.label(let label)): return .elementLabel(label: label)
        case .pixel(let pixel):
            let point = try windowPoint(of: pixel)
            return .windowPoint(point: Point(x: Double(point.x), y: Double(point.y)))
        }
    }

    private func scroll(_ direction: ScrollDirection, amount: Int, at pixel: PixelPoint?) throws {
        let point = try pixel.map { try windowPoint(of: $0) }
        let pointOptions = point.map { ["--x", String($0.x), "--y", String($0.y)] } ?? []
        try run("scroll", ["--direction", direction.rawValue, "--amount", String(amount)] + pointOptions)
    }

    private func type(_ text: String) throws {
        try withTemporaryFile(files.typedText, containing: text) {
            try run("type", ["--text-file", $0.path])
        }
    }

    /// Window-relative whole points, which is what macui's click and scroll take.
    private func windowPoint(of pixel: PixelPoint) throws -> (x: Int, y: Int) {
        let point = try convertToPoint(pixel, screenSize: try captureWindow().windowSize)
        return (Int(point.x.rounded()), Int(point.y.rounded()))
    }

    // MARK: Commands on the app

    /// Runs the command with the app of the session as its target.
    @discardableResult
    private func run(_ command: String, _ options: [String] = []) throws -> MacAppAnswer {
        try commands.run([command] + (try appControl.macUITargetArguments(for: status.app)) + options)
    }

    /// Writes the window's screenshot to `screen.png` and returns the window's size in points and the cursor the
    /// picture shows.
    private func captureWindow() throws -> (windowSize: Size, cursor: String?) {
        let answer = try run("capture", ["--output", files.screenshotPNG.path])
        guard let window = answer.window else { throw makeNoWindowError() }
        return (Size(width: window.width, height: window.height), answer.cursor)
    }

    private func makeNoWindowError() -> CommandLineError {
        .refused("\(status.app.bundleID) has no window on screen; if it was closed, reopen it from the Window menu")
    }

    private func readTree(maxDepth: Int?) throws -> MacAppAnswer {
        try run("tree", maxDepth.map { ["--max-depth", String($0)] } ?? [])
    }

    /// The tree with its frames made relative to the window and scaled like the window's screenshot.
    private func readTreeInScreenshotPixels(maxDepth: Int?) throws -> UIResult {
        let answer = try readTree(maxDepth: maxDepth)
        guard let window = answer.window else {
            throw makeNoWindowError()
        }
        let geometry = ScreenshotGeometry(pointSize: Size(width: window.width, height: window.height))
        let origin = Point(x: window.x, y: window.y)
        let tree = (answer.tree ?? []).map { $0.mappingFrames { geometry.pixelFrame(of: $0, origin: origin) } }
        return UIResult(tree: tree, treeScale: geometry.scale)
    }

    private func auditInScreenshotPixels() throws -> UIResult {
        let answer = try commands.audit(types: AuditFinding.allTypes)
        let geometry = ScreenshotGeometry(pointSize: Size(width: answer.window.width, height: answer.window.height))
        let origin = Point(x: answer.window.x, y: answer.window.y)
        let findings = answer.findings.map { finding in
            UIAuditFinding(
                type: finding.type, text: "\(finding.summary): \(finding.details)",
                element: finding.identifier.isEmpty ? nil : finding.identifier,
                frame: finding.frame.map { geometry.pixelFrame(of: $0, origin: origin) })
        }
        return UIResult(treeScale: geometry.scale, audit: UIAudit(findings: findings, skipped: answer.skipped))
    }
}
