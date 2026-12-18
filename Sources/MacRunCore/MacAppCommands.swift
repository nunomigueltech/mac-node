import Foundation
import UICore
import XCDriverCore

/// What a command on the app of a macOS session answers: the frontmost window's frame in screen points and the
/// accessibility tree, each when the command reads it. This is the part of `macui`'s JSON output that is used.
struct MacAppAnswer: Decodable, Equatable {
    var window: Frame?
    var tree: [AccessibilityNode]?
}

/// Runs one target-bound `macui` argument list (the command's name, `--pid --bundle-id --app-path`, then the
/// command's options) and returns what `macui` would print. `macui` does it through `AppControl`, which needs its
/// Accessibility and Screen Recording grants; the XCTest driver needs none.
protocol MacAppCommandRunning {
    func run(_ arguments: [String]) throws -> MacAppAnswer
    /// Only the XCTest driver can drag; `macui` refuses.
    func drag(_ drag: DriverDrag) throws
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
        if let outputPath = Self.capturePath(of: arguments) { try writePNG(of: response, to: outputPath) }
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
        if [65, 77].contains(response.exitCode) {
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

    private func writePNG(of response: DriverResponse, to outputPath: String) throws {
        guard let png = response.pngBase64.flatMap({ Data(base64Encoded: $0) }) else {
            throw CommandLineError.internalFailure(
                "The XCTest driver's capture has no PNG. " + XCTestDriverClient.fallbackAdvice)
        }
        try png.write(to: URL(filePath: outputPath), options: .atomic)
    }
}
