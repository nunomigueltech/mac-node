import Foundation
import UICore

/// Acts on the app of a macOS session through `macui`, which refuses anything outside that app.
/// The pid, bundle id and app path come from the session's state, never from the client.
struct MacUIDriver: UIDriver {
    static let toolTimeoutSeconds: TimeInterval = 20

    let appControl: AppControl
    let files: SessionFiles
    private(set) var status: SessionStatus

    init(appControl: AppControl, files: SessionFiles, status: SessionStatus) {
        self.appControl = appControl
        self.files = files
        self.status = status
    }

    mutating func perform(_ operation: UIOperation) throws -> UIResult {
        switch operation {
        case .launch(let arguments): try restartApp(arguments: arguments)
        case .terminate: try stopApp()
        case .reset: try resetApp()
        case .screenshot: break
        case .tree(let maxDepth): return try readTreeInScreenshotPixels(maxDepth: maxDepth)
        case .logs(let maxBytes): return UIResult(logs: try readAppLogs(maxBytes: maxBytes))
        case .tap(let target): try tap(target)
        case .type(let text): try type(text)
        case .key(let key, let modifiers):
            let modifierOptions = modifiers.flatMap { ["--modifier", $0.rawValue] }
            try runTargetCommand("key", ["--key", key.name] + modifierOptions)
        case .scroll(let direction, let amount, let target): try scroll(direction, amount: amount, at: target)
        case .waitFor(let query, let timeoutSeconds, let toBeGone):
            try waitForElement(query, toBeGone: toBeGone, timeoutSeconds: timeoutSeconds) {
                try readTree(maxDepth: nil).tree
            }
        case .menuSelect(let items):
            try runTargetCommand("menu", items.flatMap { ["--item", $0] })
        case .windowResize(let width, let height):
            try runTargetCommand("resize", ["--width", String(width), "--height", String(height)])
        case .appearance(let mode):
            status.appearance = mode
            try restartApp(arguments: [])
        case .swipe:
            throw CommandLineError.invalidInput("swipe is iOS only; use scroll")
        case .openURL, .setLocation, .push, .grant, .device:
            throw operation.unsupportedError(onlyOn: "iOS")
        }
        return UIResult()
    }

    func captureScreenshot() throws -> UIScreenshot? {
        guard status.app.pid != nil else { return nil }
        let windowSize = try captureWindow()
        return try UIScreenshot.encode(pngAt: files.screenshotPNG, pointSize: windowSize)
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
            outputLog: files.appOutputLog, arguments: appearanceArguments + arguments)
        status.homeGeneration = homeGeneration
    }

    /// Added by this driver after the client's arguments were validated, so the leading "-" is intended.
    private var appearanceArguments: [String] {
        status.appearance == .dark ? ["-AppleInterfaceStyle", "Dark"] : []
    }

    // MARK: Input

    private func tap(_ target: UITarget) throws {
        switch target {
        case .element(.identifier(let identifier)): try runTargetCommand("press", ["--id", identifier])
        case .element(.label(let label)): try runTargetCommand("press", ["--label", label])
        case .pixel(let x, let y): try click(atPixelX: x, pixelY: y)
        }
    }

    private func click(atPixelX x: Int, pixelY y: Int) throws {
        let (pointX, pointY) = try windowPoint(pixelX: x, pixelY: y)
        try runTargetCommand("click", ["--x", String(pointX), "--y", String(pointY)])
    }

    private func scroll(_ direction: ScrollDirection, amount: Int, at target: UITarget?) throws {
        var options = ["--direction", direction.rawValue, "--amount", String(amount)]
        if case .pixel(let x, let y)? = target {
            let (pointX, pointY) = try windowPoint(pixelX: x, pixelY: y)
            options += ["--x", String(pointX), "--y", String(pointY)]
        }
        try runTargetCommand("scroll", options)
    }

    private func type(_ text: String) throws {
        try withTemporaryFile(files.typedText, containing: text) { try runTargetCommand("type", ["--text-file", $0.path]) }
    }

    /// Window-relative whole points, which is what macui's click and scroll take.
    private func windowPoint(pixelX: Int, pixelY: Int) throws -> (x: Int, y: Int) {
        let point = try convertToPoint(pixelX: pixelX, pixelY: pixelY, screenSize: try captureWindow())
        return (Int(point.x.rounded()), Int(point.y.rounded()))
    }

    // MARK: macui

    @discardableResult
    private func runTargetCommand(_ command: String, _ options: [String]) throws -> Data {
        let targetOptions = try appControl.macUITargetArguments(for: status.app)
        return try appControl.runMacUI(
            [command] + targetOptions + options, timeoutSeconds: Self.toolTimeoutSeconds)
    }

    /// Writes the window's screenshot to `screen.png` and returns the window's size in points.
    private func captureWindow() throws -> Size {
        let output = try runTargetCommand("capture", ["--output", files.screenshotPNG.path])
        let captured = try JSONDecoder().decode(CaptureOutput.self, from: output)
        return Size(width: captured.window.width, height: captured.window.height)
    }

    private func readTree(maxDepth: Int?) throws -> TreeOutput {
        let options = maxDepth.map { ["--max-depth", String($0)] } ?? []
        let output = try runTargetCommand("tree", options)
        return try JSONDecoder().decode(TreeOutput.self, from: output)
    }

    /// The tree with its frames made relative to the window and scaled like the window's screenshot.
    private func readTreeInScreenshotPixels(maxDepth: Int?) throws -> UIResult {
        let output = try readTree(maxDepth: maxDepth)
        guard let window = output.window else {
            throw CommandLineError.refused("\(status.app.bundleID) has no window on screen")
        }
        let geometry = ScreenshotGeometry(pointSize: Size(width: window.width, height: window.height))
        let origin = Point(x: window.x, y: window.y)
        let tree = output.tree.map { $0.mappingFrames { geometry.pixelFrame(of: $0, origin: origin) } }
        return UIResult(tree: tree, treeScale: geometry.scale)
    }
}

private struct CaptureOutput: Decodable {
    let window: Frame
}

private struct TreeOutput: Decodable {
    /// The frontmost window, which the screenshot shows; absent when the app has none on screen.
    let window: Frame?
    let tree: [AccessibilityNode]
}
