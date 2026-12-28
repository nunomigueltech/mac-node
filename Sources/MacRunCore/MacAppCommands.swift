import Foundation
import LiveCopyCore
import UICore
import XCDriverCore

/// What a command on the app of a macOS session answers: the capture area's frame in screen points and the
/// accessibility tree, each when the command reads it. This is the part of `macui`'s JSON output that is used.
struct MacAppAnswer: Decodable, Equatable {
    var window: Frame?
    var tree: [AccessibilityNode]?
    var menu: [MenuEntry]?
    /// The cursor that the capture shows (see `DriverResponse.cursor`); nil where none is known.
    var cursor: String?
}

/// A hidden copy's audit, its frames and its window in screen points.
struct MacAppAudit {
    let window: Frame
    let findings: [AuditFinding]
    let skipped: [String]
}

/// Runs one target-bound `macui` argument list (the command's name, `--pid --bundle-id --app-path`, then the
/// command's options) and returns what `macui` would print. `macui` does it through `AppControl`, which needs its
/// Accessibility and Screen Recording grants; the XCTest driver needs none.
protocol MacAppCommandRunning {
    func run(_ arguments: [String]) throws -> MacAppAnswer
    /// The XCTest driver and the hidden copy of a live session can drag; `macui` refuses.
    func drag(_ drag: DriverDrag) throws
    /// Only the hidden copy of a live session takes these.
    func click(at target: DragEndpoint, button: MouseButton, count: Int, modifiers: [Modifier]) throws
    func hover(at target: DragEndpoint) throws
    func listMenu(path: [String]) throws -> [MenuEntry]
    func audit(types: [String]) throws -> MacAppAudit
    func setAppearance(_ mode: AppearanceMode) throws
}

extension MacAppCommandRunning {
    func click(at target: DragEndpoint, button: MouseButton, count: Int, modifiers: [Modifier]) throws {
        preconditionFailure("A click with another button or count is refused before the driver outside live sessions")
    }

    func hover(at target: DragEndpoint) throws {
        preconditionFailure("hover is refused before the driver outside live sessions")
    }

    func listMenu(path: [String]) throws -> [MenuEntry] {
        preconditionFailure("menu-list is refused before the driver outside live sessions")
    }

    func audit(types: [String]) throws -> MacAppAudit {
        preconditionFailure("audit is refused before the driver outside live sessions")
    }

    func setAppearance(_ mode: AppearanceMode) throws {
        preconditionFailure("appearance is refused before the driver outside live sessions")
    }
}

extension AppControl: MacAppCommandRunning {
    func run(_ arguments: [String]) throws -> MacAppAnswer {
        try JSONDecoder().decode(
            MacAppAnswer.self, from: try runMacUI(arguments, timeoutSeconds: MacOSUIDriver.toolTimeoutSeconds))
    }

    func drag(_ drag: DriverDrag) throws {
        throw CommandLineError.invalidInput(
            "drag needs the XCTest driver, and this session uses driver \"macui\", which cannot start a drag; "
                + "end it and start a new session with the default driver")
    }
}

/// Sends the argument list to the XCTest driver of the session. `capture` is answered with the PNG, which is
/// written to the path of its `--output`, as `macui` does. A reply is turned into what `macui` would have printed.
struct XCTestCommandRunner: MacAppCommandRunning {
    let appControl: AppControl
    let client: XCTestDriverClient

    func run(_ arguments: [String]) throws -> MacAppAnswer {
        let response = try client.run(.macui(arguments: arguments))
        guard response.exitCode == 0 else { throw makeError(for: response) }
        if let outputPath = Self.capturePath(of: arguments), try !response.writePNG(to: outputPath) {
            throw CommandLineError.internalFailure(
                "The XCTest driver's capture has no PNG. " + XCTestDriverClient.fallbackAdvice)
        }
        return MacAppAnswer(window: response.window, tree: response.tree)
    }

    func drag(_ drag: DriverDrag) throws {
        let response: DriverResponse
        do {
            response = try client.exchange(.drag(drag: drag))
        } catch let failure as XCTestDriverClient.TransportFailure {
            // macui cannot drag, so the advice to fall back to it does not apply.
            throw CommandLineError.internalFailure("\(failure.description). End this session and start a new one.")
        }
        guard response.exitCode == 0 else { throw makeError(for: response, advice: nil) }
    }

    /// 65 (invalid input) and 77 (refused) mean what they mean for `macui`. Any other code is the driver's own failure and
    /// is reported as 70, with the driver's message and `advice` when there is one.
    private func makeError(
        for response: DriverResponse, advice: String? = XCTestDriverClient.fallbackAdvice
    ) -> CommandLineError {
        let message = response.message ?? ""
        if CommandLineError.makeCallerError(exitCode: response.exitCode, message: message) != nil {
            return appControl.makeError(forMacUIExitStatus: response.exitCode, message: message)
        }
        let sentences = [message, advice ?? ""].filter { !$0.isEmpty }
        if sentences.isEmpty { return .internalFailure("The XCTest driver failed with exit code \(response.exitCode)") }
        return .internalFailure(sentences.joined(separator: ". "))
    }

    private static func capturePath(of arguments: [String]) -> String? {
        guard case .targetBound(_, .capture(let outputPath))? = try? MacUICommandLine.parse(arguments) else { return nil }
        return outputPath
    }
}

/// Runs a macOS session's commands on the hidden copy, as `XCTestCommandRunner` does through the XCTest driver.
struct LiveCommandRunner: MacAppCommandRunning {
    private static let replyTimeoutSeconds: TimeInterval = 20

    let pipe: LiveCopyPipe

    func run(_ arguments: [String]) throws -> MacAppAnswer {
        guard case .targetBound(_, let action) = try MacUICommandLine.parse(arguments) else {
            preconditionFailure("\(arguments) is not a command on the app")
        }
        // The copy is sandboxed and cannot read the session's folder, so the text travels in the request.
        var text: String?
        if case .type(let textFilePath) = action { text = try String(contentsOfFile: textFilePath, encoding: .utf8) }

        let response = try exchange(.macui(arguments: arguments), text: text)
        if case .capture(let outputPath) = action, try !response.writePNG(to: outputPath) {
            throw CommandLineError.internalFailure("The live app's capture has no picture")
        }
        return MacAppAnswer(window: response.window, tree: response.tree, cursor: response.cursor)
    }

    func drag(_ drag: DriverDrag) throws {
        _ = try exchange(.drag(drag: drag))
    }

    func click(at target: DragEndpoint, button: MouseButton, count: Int, modifiers: [Modifier]) throws {
        _ = try exchange(.click(at: target, button: button, count: count, modifiers: modifiers))
    }

    func hover(at target: DragEndpoint) throws {
        _ = try exchange(.hover(at: target))
    }

    func listMenu(path: [String]) throws -> [MenuEntry] {
        try exchange(.menuList(path: path)).menu ?? []
    }

    func setAppearance(_ mode: AppearanceMode) throws {
        _ = try exchange(.appearance(mode: mode))
    }

    func audit(types: [String]) throws -> MacAppAudit {
        // The copy gives an audit 60 s.
        let response = try exchange(.audit(types: types), timeoutSeconds: 70)
        guard let findings = response.findings, let window = response.window else {
            throw CommandLineError.internalFailure("The hidden copy's audit gave no result")
        }
        return MacAppAudit(window: window, findings: findings, skipped: response.skipped ?? [])
    }

    private func exchange(
        _ command: DriverCommand, text: String? = nil, timeoutSeconds: TimeInterval = replyTimeoutSeconds
    ) throws -> DriverResponse {
        let response = try pipe.exchange(command, text: text, timeoutSeconds: timeoutSeconds)
        guard response.exitCode == 0 else { throw Self.makeError(for: response) }
        return response
    }

    private static func makeError(for response: DriverResponse) -> CommandLineError {
        let message = response.message ?? "The live app failed with exit code \(response.exitCode)"
        return CommandLineError.makeCallerError(exitCode: response.exitCode, message: message)
            ?? .internalFailure(message)
    }
}

extension CommandLineError {
    /// The error for the exit codes that blame the call, 65 (invalid input) and 77 (refused), or nil for any other.
    static func makeCallerError(exitCode: Int32, message: String) -> CommandLineError? {
        switch exitCode {
        case 65: .invalidInput(message)
        case 77: .refused(message)
        default: nil
        }
    }
}

extension DriverResponse {
    /// Writes the reply's picture to `path`. Returns false when it has none.
    fileprivate func writePNG(to path: String) throws -> Bool {
        guard let png = pngBase64.flatMap({ Data(base64Encoded: $0) }) else { return false }
        try png.write(to: URL(filePath: path), options: .atomic)
        return true
    }
}
