import Foundation

public enum DispatchLog {
    public static let maximumCommandLength = 1024
    private static let truncationMarker = "…"
    static let redactionMarker = "<redacted>"
    /// Typed text and push payloads must never reach the log.
    private static let secretOptions: Set<String> = ["--text", "--payload"]

    private struct Entry: Encodable {
        let time: String
        let verdict: String
        let reason: String?
        let command: String?
    }

    public struct WriteFailure: Error, CustomStringConvertible {
        public let description: String
    }

    /// One JSON object on one line, without a trailing newline.
    public static func formatLine(time: Date, originalCommand: String?, decision: DispatchDecision) -> String {
        let verdict: String
        let reason: String?
        switch decision {
        case .execute:
            verdict = "allowed"
            reason = nil
        case .refuse(let refusalReason):
            verdict = "refused"
            reason = refusalReason
        }
        let entry = Entry(
            time: time.formatted(.iso8601),
            verdict: verdict,
            reason: reason,
            command: originalCommand.map(redactingSecrets).map(truncated)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try! encoder.encode(entry)
        return String(decoding: data, as: UTF8.self)
    }

    public static func defaultLogFile() throws -> URL {
        guard let passwordEntry = getpwuid(getuid()) else {
            throw WriteFailure(description: "cannot look up the home directory of uid \(getuid())")
        }
        let home = String(cString: passwordEntry.pointee.pw_dir)
        return URL(filePath: home).appending(path: "Library/Logs/mac-node/dispatch.log")
    }

    public static func append(line: String, to logFile: URL) throws {
        try FileManager.default.createDirectory(
            at: logFile.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        let descriptor = open(logFile.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard descriptor >= 0 else {
            throw WriteFailure(description: "cannot open \(logFile.path): \(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }

        let bytes = Array((line + "\n").utf8)
        guard write(descriptor, bytes, bytes.count) == bytes.count else {
            throw WriteFailure(description: "cannot write \(logFile.path): \(String(cString: strerror(errno)))")
        }
    }

    /// Replaces the value after `--text` and after `--payload` with `<redacted>`. A command that cannot be split
    /// into words is cut right after its first secret option, because where the value ends is unknown.
    static func redactingSecrets(_ command: String) -> String {
        guard let words = try? CommandSplitter.splitWithRanges(command) else {
            return redactingEverythingAfterFirstSecretOption(command)
        }
        var redacted = ""
        var copiedUpTo = command.unicodeScalars.startIndex
        for (index, word) in words.enumerated() where index > 0 && secretOptions.contains(words[index - 1].text) {
            redacted += String(command.unicodeScalars[copiedUpTo..<word.range.lowerBound]) + redactionMarker
            copiedUpTo = word.range.upperBound
        }
        return redacted + String(command.unicodeScalars[copiedUpTo...])
    }

    private static func redactingEverythingAfterFirstSecretOption(_ command: String) -> String {
        let firstOptionRange = secretOptions
            .compactMap { command.range(of: $0) }
            .min { $0.lowerBound < $1.lowerBound }
        guard let firstOptionRange else { return command }
        return String(command[..<firstOptionRange.upperBound]) + " " + redactionMarker
    }

    private static func truncated(_ command: String) -> String {
        guard command.count > maximumCommandLength else { return command }
        return String(command.prefix(maximumCommandLength)) + truncationMarker
    }
}
