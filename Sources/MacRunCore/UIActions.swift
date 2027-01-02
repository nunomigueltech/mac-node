import Foundation
import LiveCopyCore
import UICore
import XCDriverCore

/// A JPEG screenshot, one image pixel per point unless the long edge was capped (see `ScreenshotGeometry`).
struct UIScreenshot: Encodable, Equatable {
    let mimeType = "image/jpeg"
    let data: String
    let width: Int
    let height: Int
    /// Image pixels per point.
    let scale: Double
    /// The shape of the mouse cursor in a live app's picture; nil where the picture has none to name.
    var cursor: String?

    private enum CodingKeys: String, CodingKey {
        case mimeType = "mime_type"
        case data, width, height, scale, cursor
    }

    /// Renders the PNG at `url`, which shows `pointSize` points, at the size `ScreenshotGeometry` prescribes.
    static func encode(pngAt url: URL, pointSize: Size) throws -> UIScreenshot {
        let geometry = ScreenshotGeometry(pointSize: pointSize)
        let imageSize = geometry.imageSize
        let jpeg = try JPEGEncoding.encode(
            imageAt: url, sizing: .exact(pixelWidth: imageSize.width, pixelHeight: imageSize.height))
        return UIScreenshot(
            data: jpeg.data.base64EncodedString(), width: jpeg.pixelWidth, height: jpeg.pixelHeight,
            scale: geometry.scale)
    }
}

struct AppLogChunk: Equatable {
    let text: String
    /// More output is waiting beyond this chunk.
    let truncated: Bool
}

/// What an action returns besides the screenshot.
struct UIResult: Equatable {
    /// Node frames in screenshot pixels, which `treeScale` relates to points.
    var tree: [AccessibilityNode]?
    var treeScale: Double?
    var logs: AppLogChunk?
    var menu: [MenuEntry]?
    var audit: UIAudit?
}

/// One finding of an accessibility audit, its frame in screenshot pixels.
struct UIAuditFinding: Encodable, Equatable {
    let type: String
    let text: String
    /// The accessibility identifier of the element; nil when it has none or the finding names no element.
    let element: String?
    let frame: Frame?
}

/// What an audit found and what it could not check.
struct UIAudit: Equatable {
    let findings: [UIAuditFinding]
    let skipped: [String]
}

/// The JSON object `mac-run ui` prints.
struct UIOutput: Encodable {
    let sessionID: String
    let action: String
    var tree: [AccessibilityNode]?
    var coordinateSpace: String?
    var scale: Double?
    var logs: String?
    var truncated: Bool?
    var menu: [MenuEntry]?
    var findings: [UIAuditFinding]?
    var skipped: [String]?
    /// Whether a live app that was started again has the data it had before.
    var data: LiveData?
    var note: String?
    var screenshot: UIScreenshot?

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case action, tree, scale, logs, truncated, menu, findings, skipped, data, note, screenshot
        case coordinateSpace = "coordinate_space"
    }
}

/// Acts on the app of one session. `MacOSUIDriver` and `IOSUIDriver` differ in the tools they call
/// and in what they accept; the rest of an action is the same.
protocol UIDriver {
    var files: SessionFiles { get }
    /// The session's status including what the actions changed (pid, home generation).
    var status: SessionStatus { get }

    mutating func perform(_ operation: UIOperation) throws -> UIResult
    /// Nil when there is nothing to show, such as a macOS app that was terminated.
    func captureScreenshot() throws -> UIScreenshot?
}

extension SessionFiles {
    var screenshotPNG: URL { internalDirectory.appending(path: "screen.png") }
    /// The text of a `ui type` call, for the length of that call only.
    var typedText: URL { internalDirectory.appending(path: "type.txt") }

    func appendToLog(_ text: String) {
        try? LogFile.appendLine("[mac-run] \(text)", to: log)
    }
}

extension MacRun {
    func performUI(_ request: UIRequest) throws -> UIOutput {
        let session = try resolveActiveSession(request.sessionID)
        defer { session.release() }
        try requireSupported(request, on: session.request.target)
        let appControl = try makeAppControl()
        switch session.request.target {
        case .mac:
            let commands: any MacAppCommandRunning =
                session.request.driver == .xctest
                ? XCTestCommandRunner(
                    appControl: appControl, client: XCTestDriverClient(requestFile: session.files.xcTestDriverRequestFile))
                : appControl
            var driver = MacOSUIDriver(
                appControl: appControl, files: session.files, commands: commands, status: session.status)
            return try perform(request, with: &driver, in: session)
        case .live:
            let commands = LiveCommandRunner(
                pipe: LiveCopyPipe(files: session.files.liveCopyFiles))
            var driver = MacOSUIDriver(
                appControl: appControl, files: session.files, commands: commands, status: session.status)
            switch request.operation {
            case .launch(let arguments, let isKeyboardNavigationOn):
                if isKeyboardNavigationOn == true, let appJob = JobID(validating: session.request.appJobID) {
                    try refuseKeyboardNavigationInLightCopy(of: appJob)
                }
                return try changeLiveApp(
                    .launch(arguments: arguments, isKeyboardNavigationOn: isKeyboardNavigationOn),
                    for: request, with: driver, in: session)
            case .terminate: return try changeLiveApp(.terminate, for: request, with: driver, in: session)
            case .logs: break
            default:
                guard session.status.app.pid != nil else {
                    throw CommandLineError.invalidInput(
                        "No app is running in this session (app_terminate quit it, it crashed, or it did not start again); call app_launch")
                }
            }
            return try perform(request, with: &driver, in: session)
        case .ios:
            var driver = try IOSUIDriver(appControl: appControl, files: session.files, status: session.status)
            return try perform(request, with: &driver, in: session)
        }
    }

    /// The session keeper quits and starts a live app; the screenshot is taken of the copy it left running.
    private func changeLiveApp(
        _ change: LiveAppChange, for request: UIRequest, with driver: MacOSUIDriver, in session: ActiveSession
    ) throws -> UIOutput {
        if case .launch(let arguments, _) = change {
            do {
                try CopyLaunch.checkLaunchArguments(arguments)
            } catch {
                throw CommandLineError.invalidInput("\(error)")
            }
        }
        let result = try session.store.askKeeper(to: change, of: session.id, now: clock())
        if let problem = result.error { throw CommandLineError.invalidInput(problem) }

        var output = UIOutput(sessionID: session.id.rawValue, action: request.action.rawValue)
        output.data = result.data
        output.note = result.note
        let changedApp = MacOSUIDriver(
            appControl: driver.appControl, files: driver.files, commands: driver.commands,
            status: try session.store.readStoredStatus(session.id))
        output.screenshot = try changedApp.captureScreenshot()
        try session.store.touchActivity(session.id, now: clock())
        return output
    }

    private func requireSupported(_ request: UIRequest, on target: SessionTarget) throws {
        if case .launch(_, true?) = request.operation, target != .live {
            throw CommandLineError.invalidInput(KeyboardNavigation.liveOnlyMessage)
        }
        guard !request.operation.isSupported(on: target) else { return }
        if target == .live {
            throw CommandLineError.invalidInput(
                "\(request.action.rawValue) is not supported in a live app; end the session and start a new one, with target desktop if you need this action")
        }
        switch request.operation {
        case .hover, .menuList, .audit:
            throw CommandLineError.invalidInput("\(request.action.rawValue) is for target live only")
        case .tap:
            throw CommandLineError.invalidInput("\(request.action.rawValue) --button right, --count 2 and --modifier are for target live only")
        case .appearance:
            throw CommandLineError.invalidInput(
                "\(request.action.rawValue) is for iOS and target live only; a desktop app follows the system appearance, "
                    + "which is shared by builder's desktop and not changed by mac-node. To see it in dark mode, use "
                    + "target live for Carrel Writer, or have the app read a launch argument (app_launch arguments)")
        default: break
        }
        let supportedPlatform = target == .mac ? "iOS" : "macOS"
        let hint = request.action == .swipe ? "; use scroll" : ""
        throw CommandLineError.invalidInput("\(request.action.rawValue) is \(supportedPlatform) only\(hint)")
    }

    private func perform(
        _ request: UIRequest, with driver: inout some UIDriver, in session: ActiveSession
    ) throws -> UIOutput {
        let outcome = Result { try driver.perform(request.operation) }
        try saveChangedStatus(driver.status, of: session)
        let result = try outcome.get()

        var output = UIOutput(sessionID: session.id.rawValue, action: request.action.rawValue)
        output.tree = result.tree
        output.findings = result.audit?.findings
        output.skipped = result.audit?.skipped
        if result.tree != nil || result.audit != nil { output.coordinateSpace = "screenshot_pixels" }
        output.scale = result.treeScale
        output.logs = result.logs?.text
        output.truncated = result.logs?.truncated
        output.menu = result.menu
        if request.operation.capturesScreenshot {
            output.screenshot = try driver.captureScreenshot()
        }
        try session.store.touchActivity(session.id, now: clock())
        return output
    }

    /// An action that stopped or restarted the app must leave its new pid behind, also when it failed halfway.
    private func saveChangedStatus(_ status: SessionStatus, of session: ActiveSession) throws {
        guard status != session.status else { return }
        try session.store.writeStatus(status, for: session.id)
    }
}

// MARK: Shared by both drivers

extension UIDriver {
    /// Writes `text` to `file` (readable by the owner only) and removes the file again on every path.
    @discardableResult
    func withTemporaryFile<Value>(_ file: URL, containing text: String, _ body: (URL) throws -> Value) throws -> Value {
        try? FileManager.default.removeItem(at: file)
        let isCreated = FileManager.default.createFile(
            atPath: file.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600])
        defer { try? FileManager.default.removeItem(at: file) }
        guard isCreated else { throw CommandLineError.internalFailure("Cannot write \(file.path)") }
        return try body(file)
    }

    /// Returns what the app wrote since the last call, at most `maxBytes`, and moves the cursor past it.
    /// `isHarnessLog` says that `logFile` is a live app's, which holds the harness's lines too.
    func readAppLogs(maxBytes: Int, from logFile: URL, isHarnessLog: Bool = false) throws -> AppLogChunk {
        let cursorFile = files.logsCursor
        let storedCursor = (try? String(contentsOf: cursorFile, encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard let log = try? FileHandle(forReadingFrom: logFile) else {
            return AppLogChunk(text: "", truncated: false)
        }
        defer { try? log.close() }

        let logSize = Int(try log.seekToEnd())
        let startOffset = storedCursor.flatMap { $0 <= logSize ? $0 : nil } ?? 0  // A relaunch may have emptied the log.
        try log.seek(toOffset: UInt64(startOffset))
        // The harness's lines do not count towards `maxBytes`, so the chunk is cut after they are left out.
        let bytes = try (isHarnessLog ? log.readToEnd() : log.read(upToCount: maxBytes)) ?? Data()

        let (text, consumedByteCount) =
            isHarnessLog
            ? Self.readAppLines(in: bytes, maxBytes: maxBytes) : Self.decodeWholeCharacters(bytes)
        let endOffset = startOffset + consumedByteCount
        try Data(String(endOffset).utf8).write(to: cursorFile, options: .atomic)
        return AppLogChunk(text: text, truncated: endOffset < logSize)
    }

    private static var harnessLinePrefixes: [Data] { [Data("HARNESS ".utf8), Data("GUARD ".utf8)] }

    /// What the app itself wrote in `bytes` of a harness log: at most `maxBytes` of it, in whole lines unless one
    /// line is longer, and how many of `bytes` that used up.
    private static func readAppLines(in bytes: Data, maxBytes: Int) -> (text: String, byteCount: Int) {
        var appBytes = Data()
        var offset = bytes.startIndex
        while offset < bytes.endIndex {
            let lineEnd = bytes[offset...].firstIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? bytes.endIndex
            let line = bytes[offset..<lineEnd]
            if !harnessLinePrefixes.contains(where: line.starts(with:)) {
                if appBytes.count + line.count > maxBytes {
                    guard appBytes.isEmpty else { break }
                    let part = decodeWholeCharacters(line.prefix(maxBytes))
                    return (part.text, offset - bytes.startIndex + part.byteCount)
                }
                appBytes += line
            }
            offset = lineEnd
        }
        return (String(decoding: appBytes, as: UTF8.self), offset - bytes.startIndex)
    }

    /// Leaves out a character that the chunk ends in the middle of; the next call returns it whole.
    private static func decodeWholeCharacters(_ bytes: Data) -> (text: String, byteCount: Int) {
        let longestCharacterTail = 3
        for droppedByteCount in 0...min(longestCharacterTail, bytes.count) {
            let prefix = bytes.dropLast(droppedByteCount)
            if prefix.isEmpty && !bytes.isEmpty { break }  // A chunk smaller than one character still moves on.
            if let text = String(data: prefix, encoding: .utf8) { return (text, prefix.count) }
        }
        return (String(decoding: bytes, as: UTF8.self), bytes.count)
    }
}

/// The pixel of a screenshot as a point of the screen it shows, refusing pixels outside the image.
func convertToPoint(_ pixel: PixelPoint, screenSize: Size) throws -> Point {
    let geometry = ScreenshotGeometry(pointSize: screenSize)
    let imageSize = geometry.imageSize
    guard pixel.x < imageSize.width, pixel.y < imageSize.height else {
        throw CommandLineError.invalidInput(
            "Coordinates (\(pixel.x), \(pixel.y)) are outside the \(imageSize.width)x\(imageSize.height) pixel screenshot")
    }
    return geometry.point(forPixelX: Double(pixel.x), pixelY: Double(pixel.y))
}

/// Polls `readTree` until the element appears (exactly one match) or, with `toBeGone`, has none.
func waitForElement(
    _ query: ElementQuery, toBeGone: Bool, timeoutSeconds: Int, pollSeconds: TimeInterval = 0.5,
    readTree: () throws -> [AccessibilityNode]
) throws {
    let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
    var lastProblem: String?
    while true {
        let roots = try readTree()
        if toBeGone {
            if !isPresent(query, in: roots) { return }
        } else {
            do {
                _ = try query.findSingleMatch(in: roots)
                return
            } catch {
                lastProblem = String(describing: error)
            }
        }
        let secondsLeft = deadline.timeIntervalSinceNow
        guard secondsLeft > 0 else {
            let change = toBeGone ? "disappear" : "appear"
            throw CommandLineError.invalidInput(
                "Timed out after \(timeoutSeconds) s waiting for \(query.description) to \(change)"
                    + (lastProblem.map { ": \($0)" } ?? ""))
        }
        Thread.sleep(forTimeInterval: min(pollSeconds, secondsLeft))
    }
}

private func isPresent(_ query: ElementQuery, in roots: [AccessibilityNode]) -> Bool {
    roots.flatMap { $0.flattened() }.contains { node in
        switch query {
        case .identifier(let identifier): node.identifier == identifier
        case .label(let label): node.label == label
        }
    }
}
