import Foundation
import UICore

/// The argument lists for AXe. The udid always comes from the session, and every free-form value follows
/// the option that owns it, so it cannot be read as an option of its own.
enum AXeInvocation {
    /// `--output json` goes before the subcommand and makes AXe print one JSON envelope.
    private static let jsonOutput = ["--output", "json"]

    static func describeUI(udid: String) -> [String] {
        jsonOutput + ["describe-ui", "--udid", udid]
    }

    static func screenshot(udid: String, outputPath: String) -> [String] {
        jsonOutput + ["screenshot", "--udid", udid, "--output", outputPath]
    }

    static func tap(_ query: ElementQuery, udid: String) -> [String] {
        switch query {
        case .identifier(let identifier): jsonOutput + ["tap", "--id", identifier, "--udid", udid]
        case .label(let label): jsonOutput + ["tap", "--label", label, "--udid", udid]
        }
    }

    static func tap(x: Double, y: Double, udid: String) -> [String] {
        jsonOutput + ["tap", "-x", formatPoint(x), "-y", formatPoint(y), "--udid", udid]
    }

    static func type(fileAt path: String, udid: String) -> [String] {
        jsonOutput + ["type", "--file", path, "--udid", udid]
    }

    static func key(_ key: Key, modifiers: [Modifier], udid: String) -> [String] {
        guard !modifiers.isEmpty else { return jsonOutput + ["key", String(key.hidUsage), "--udid", udid] }
        let modifierUsages = modifiers.map { String($0.hidUsage) }.joined(separator: ",")
        return jsonOutput + ["key-combo", "--modifiers", modifierUsages, "--key", String(key.hidUsage), "--udid", udid]
    }

    /// `amount` 1...20 becomes the fraction of the screen to scroll, 0.05 per step, at most 0.95.
    static func scroll(_ direction: ScrollDirection, amount: Int, udid: String) -> [String] {
        let distance = min(0.95, max(0.05, Double(amount) * 0.05))
        return jsonOutput + [
            "gesture", "scroll-\(direction.rawValue)", "--distance", String(format: "%.2f", distance), "--udid", udid,
        ]
    }

    /// A swipe in a direction starts at the opposite screen edge: swiping up starts at the bottom edge.
    static func swipe(_ direction: ScrollDirection, udid: String) -> [String] {
        let startEdge =
            switch direction {
            case .up: "bottom"
            case .down: "top"
            case .left: "right"
            case .right: "left"
            }
        return jsonOutput + ["gesture", "swipe-from-\(startEdge)-edge", "--udid", udid]
    }

    static func swipe(from start: Point, to end: Point, udid: String) -> [String] {
        jsonOutput + [
            "swipe", "--start-x", formatPoint(start.x), "--start-y", formatPoint(start.y),
            "--end-x", formatPoint(end.x), "--end-y", formatPoint(end.y), "--udid", udid,
        ]
    }

    static func button(_ button: DeviceButton, udid: String) -> [String] {
        jsonOutput + ["button", button.rawValue, "--udid", udid]
    }

    private static func formatPoint(_ value: Double) -> String {
        String(format: "%.1f", value)
    }
}

/// AXe's `--output json` envelope: `{didError, error: {code, message}, data: {result}}`.
enum AXeEnvelope {
    private static let standardErrorTailLength = 500

    /// The `data.result` of a successful call, as JSON; nil when the call has none. Failures become
    /// the `CommandLineError` that their code stands for.
    static func readResult(of output: ProcessOutput) throws -> Data? {
        guard let envelope = (try? JSONSerialization.jsonObject(with: output.standardOutput)) as? [String: Any] else {
            throw CommandLineError.internalFailure(
                "AXe exited with status \(output.exitStatus) and printed no JSON envelope: "
                    + String(trimmedStandardError(of: output).prefix(standardErrorTailLength)))
        }
        let isError = (envelope["didError"] as? Bool) == true
        if isError || output.exitStatus != 0 {
            let error = envelope["error"] as? [String: Any]
            let message = (error?["message"] as? String) ?? trimmedStandardError(of: output)
            throw makeError(code: error?["code"] as? String, message: message)
        }
        guard let result = (envelope["data"] as? [String: Any])?["result"],
            JSONSerialization.isValidJSONObject(result)
        else { return nil }
        return try JSONSerialization.data(withJSONObject: result)
    }

    static func makeError(code: String?, message: String) -> CommandLineError {
        switch code {
        case "elementNotFound", "ambiguousElement": .invalidInput(message)
        case "busy": .busy(message)
        default: .internalFailure("AXe failed (\(code ?? "unknown error")): \(message)")
        }
    }

    private static func trimmedStandardError(of output: ProcessOutput) -> String {
        let text = String(decoding: output.standardError, as: UTF8.self)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
