import Foundation
import UICore

/// Acts on the session's own simulator copy through AXe (input, tree, screenshots) and `simctl`.
/// The udid comes from the session's state, never from the client.
struct IOSUIDriver: UIDriver {
    static let axeTimeoutSeconds: TimeInterval = 20

    let appControl: AppControl
    let files: SessionFiles
    let status: SessionStatus
    private let simulator: PooledSimulator

    init(appControl: AppControl, files: SessionFiles, status: SessionStatus) throws {
        guard let recorded = status.simulator else {
            throw CommandLineError.internalFailure("The session records no simulator")
        }
        self.appControl = appControl
        self.files = files
        self.status = status
        simulator = PooledSimulator(udid: recorded.udid, name: recorded.name, modelName: recorded.model)
    }

    mutating func perform(_ operation: UIOperation) throws -> UIResult {
        switch operation {
        case .launch(let arguments): try launchApp(arguments: arguments)
        case .terminate: try simctl(["terminate", simulator.udid, status.app.bundleID])
        case .reset: try resetApp()
        case .screenshot: break
        case .tree(let maxDepth):
            return try readTreeInScreenshotPixels(maxDepth: maxDepth)
        case .logs(let maxBytes): return UIResult(logs: try readAppLogs(maxBytes: maxBytes))
        case .tap(let target): try tap(target)
        case .type(let text):
            try withTemporaryFile(files.typedText, containing: text) { try runAXe(AXeInvocation.type(fileAt: $0.path, udid: simulator.udid)) }
        case .key(let key, let modifiers):
            try runAXe(AXeInvocation.key(key, modifiers: modifiers, udid: simulator.udid))
        case .scroll(let direction, let amount, let target):
            guard target == nil else {
                throw CommandLineError.invalidInput("scroll on iOS acts on the whole screen; remove --x and --y")
            }
            try runAXe(AXeInvocation.scroll(direction, amount: amount, udid: simulator.udid))
        case .swipe(let motion): try swipe(motion)
        case .waitFor(let query, let timeoutSeconds, let toBeGone):
            try waitForElement(query, toBeGone: toBeGone, timeoutSeconds: timeoutSeconds) { try describeUI() }
        case .openURL(let url): try simctl(["openurl", simulator.udid, url])
        case .setLocation(let latitude, let longitude):
            try simctl(["location", simulator.udid, "set", "\(latitude),\(longitude)"])
        case .push(let payload): try push(payload)
        case .grant(let service): try simctl(["privacy", simulator.udid, "grant", service.rawValue, status.app.bundleID])
        case .device(let button): try runAXe(AXeInvocation.button(button, udid: simulator.udid))
        case .appearance(let mode): try simctl(["ui", simulator.udid, "appearance", mode.rawValue])
        case .menuSelect, .windowResize: throw operation.unsupportedError(onlyOn: "macOS")
        }
        return UIResult()
    }

    func captureScreenshot() throws -> UIScreenshot? {
        try runAXe(AXeInvocation.screenshot(udid: simulator.udid, outputPath: files.screenshotPNG.path))
        return try UIScreenshot.encode(pngAt: files.screenshotPNG, pointSize: try readScreenSize())
    }

    // MARK: The app

    private func launchApp(arguments: [String]) throws {
        try appControl.launchIOSApp(
            status.app, on: simulator, outputLog: files.appOutputLog, arguments: arguments)
    }

    /// Erasing shuts the simulator down, which ends the app, so it is not terminated first.
    private func resetApp() throws {
        try appControl.simulatorPool.erase(simulator)
        try appControl.installIOSApp(status.app, on: simulator)
        try launchApp(arguments: [])
    }

    private func push(_ payload: String) throws {
        try withTemporaryFile(files.pushPayload, containing: payload) {
            try simctl(["push", simulator.udid, status.app.bundleID, $0.path])
        }
    }

    // MARK: Input

    private func tap(_ target: UITarget) throws {
        switch target {
        case .element(let query): try runAXe(AXeInvocation.tap(query, udid: simulator.udid))
        case .pixel(let x, let y):
            let point = try convertToPoint(pixelX: x, pixelY: y, screenSize: try readScreenSize())
            try runAXe(AXeInvocation.tap(x: point.x, y: point.y, udid: simulator.udid))
        }
    }

    private func swipe(_ motion: SwipeMotion) throws {
        switch motion {
        case .direction(let direction):
            try runAXe(AXeInvocation.swipe(direction, udid: simulator.udid))
        case .between(let ends):
            let screenSize = try readScreenSize()
            let start = try convertToPoint(pixelX: ends.fromX, pixelY: ends.fromY, screenSize: screenSize)
            let end = try convertToPoint(pixelX: ends.toX, pixelY: ends.toY, screenSize: screenSize)
            try runAXe(AXeInvocation.swipe(from: start, to: end, udid: simulator.udid))
        }
    }

    // MARK: Tools

    @discardableResult
    private func runAXe(_ arguments: [String]) throws -> Data? {
        let output = try appControl.tools.run(
            appControl.axePath, arguments, currentDirectory: nil, timeoutSeconds: Self.axeTimeoutSeconds)
        return try AXeEnvelope.readResult(of: output)
    }

    private func simctl(_ arguments: [String]) throws {
        try appControl.simulatorPool.simctl(arguments)
    }

    private func describeUI() throws -> [AccessibilityNode] {
        guard let result = try runAXe(AXeInvocation.describeUI(udid: simulator.udid)) else {
            throw CommandLineError.internalFailure("AXe describe-ui returned no result")
        }
        return try AXeDescribeUIShaping.shape(json: result)
    }

    /// The tree cut at `maxDepth` with its frames scaled like the screenshot of the screen.
    private func readTreeInScreenshotPixels(maxDepth: Int?) throws -> UIResult {
        let roots = try describeUI()
        let screenSize = try measureScreen(in: roots)
        let geometry = ScreenshotGeometry(pointSize: screenSize)
        let tree = roots.map { root in
            (maxDepth.map { root.truncated(toDepth: $0) } ?? root).mappingFrames { geometry.pixelFrame(of: $0) }
        }
        return UIResult(tree: tree, treeScale: geometry.scale)
    }

    /// The screen's size in points, from the root element of the accessibility tree.
    private func readScreenSize() throws -> Size {
        try measureScreen(in: try describeUI())
    }

    private func measureScreen(in roots: [AccessibilityNode]) throws -> Size {
        guard let root = roots.first, root.frame.width > 0, root.frame.height > 0 else {
            throw CommandLineError.internalFailure("AXe describe-ui reported no screen size")
        }
        return Size(width: root.frame.width, height: root.frame.height)
    }
}
