import Foundation
import UICore
import XCDriverCore

/// The pipe of a live session's copy: `mac-run` writes one request line into a FIFO that the copy reads as its
/// standard input, and reads the reply from the file that is the copy's standard output.
struct LiveCopyPipe {
    private static let pollSeconds: TimeInterval = 0.01

    let requestFIFO: URL
    let replyFile: URL

    init(requestFIFO: URL, replyFile: URL) {
        self.requestFIFO = requestFIFO
        self.replyFile = replyFile
    }

    init(files: SessionFiles) {
        self.init(requestFIFO: files.liveRequestFIFO, replyFile: files.liveReplyFile)
    }

    /// Sends one command and waits for its reply. The caller holds the session's `action.lock`.
    func exchange(_ command: DriverCommand, text: String? = nil, timeoutSeconds: TimeInterval) throws -> DriverResponse {
        let request = LiveRequest(id: UUID().uuidString, command: command, text: text)
        // Only this request's reply may be in the file. The copy appends, so its next write is at the new start.
        try Data().write(to: replyFile)
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        try send(try DriverJSON.encode(request), deadline: deadline)
        while true {
            // Asked before the file is read, so a reply that the copy wrote just before it exited is still found.
            let hasCopy = isReading()
            if let response = Self.findReply(to: request.id, in: (try? Data(contentsOf: replyFile)) ?? Data()) {
                return response
            }
            guard hasCopy else { throw Self.makeExitedError() }
            guard Date() < deadline else {
                throw CommandLineError.internalFailure(
                    "The hidden copy did not answer within \(Int(timeoutSeconds)) s; end the session and start a new one")
            }
            Thread.sleep(forTimeInterval: Self.pollSeconds)
        }
    }

    /// The reply with the request's id among the complete lines of `replies`; a line still being written is left out.
    static func findReply(to requestID: String, in replies: Data) -> DriverResponse? {
        let completeLines = replies.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).dropLast()
        return completeLines.lazy
            .compactMap { try? DriverJSON.decodeResponse(from: $0) }
            .first { $0.id == requestID }
    }

    private static func makeExitedError() -> CommandLineError {
        .internalFailure("The hidden copy of the app has exited; end the session and start a new one")
    }

    /// Opening a FIFO for writing fails at once when no process reads it, which is how a dead copy shows.
    private func openWriter() -> Int32 {
        open(requestFIFO.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
    }

    private func isReading() -> Bool {
        let writer = openWriter()
        guard writer >= 0 else { return false }
        close(writer)
        return true
    }

    private func send(_ line: Data, deadline: Date) throws {
        signal(SIGPIPE, SIG_IGN)
        let writer = openWriter()
        guard writer >= 0 else { throw Self.makeExitedError() }
        defer { close(writer) }
        // The leading line break ends whatever an earlier, interrupted request left in the pipe.
        let bytes = [UInt8(ascii: "\n")] + line + [UInt8(ascii: "\n")]
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { write(writer, $0.baseAddress! + offset, bytes.count - offset) }
            if written > 0 {
                offset += written
                continue
            }
            guard errno == EAGAIN, Date() < deadline else { throw Self.makeExitedError() }
            Thread.sleep(forTimeInterval: Self.pollSeconds)
        }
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

        let response = try pipe.exchange(
            .macui(arguments: arguments), text: text, timeoutSeconds: Self.replyTimeoutSeconds)
        guard response.exitCode == 0 else { throw Self.makeError(for: response) }
        if case .capture(let outputPath) = action { try Self.writePNG(of: response, to: outputPath) }
        return MacAppAnswer(window: response.window, tree: response.tree)
    }

    func drag(_ drag: DriverDrag) throws {
        preconditionFailure("drag is refused for live sessions before the driver")
    }

    private static func makeError(for response: DriverResponse) -> CommandLineError {
        let message = response.message ?? "The hidden copy failed with exit code \(response.exitCode)"
        switch response.exitCode {
        case 65: return .invalidInput(message)
        case 77: return .refused(message)
        default: return .internalFailure(message)
        }
    }

    private static func writePNG(of response: DriverResponse, to outputPath: String) throws {
        guard let png = response.pngBase64.flatMap({ Data(base64Encoded: $0) }) else {
            throw CommandLineError.internalFailure("The hidden copy's capture has no picture")
        }
        try png.write(to: URL(filePath: outputPath), options: .atomic)
    }
}
