import Foundation
import XCDriverCore

/// What the copy of an app could not do; the text says what and why.
public struct LiveCopyError: Error, CustomStringConvertible {
    public let description: String

    public init(_ description: String) {
        self.description = description
    }
}

/// The pipe of a hidden copy: whoever drives the copy writes one request line into a FIFO that the copy reads as its
/// standard input, and reads the reply from the file that is the copy's standard output.
public struct LiveCopyPipe {
    private static let pollSeconds: TimeInterval = 0.01
    /// Added to what says that a copy exited, for the client of a live session; a test's failure leaves it out.
    static let liveSessionExitedAdvice =
        ". A live session that is still active then has no app, because it crashed: call app_launch"

    let requestFIFO: URL
    let replyFile: URL
    /// Says why a copy that has exited did so.
    let harnessLog: URL

    public init(files: CopyFiles) {
        requestFIFO = files.requestFIFO
        replyFile = files.replyFile
        harnessLog = files.harnessLog
    }

    /// Sends one command and waits for its reply, until `timeoutSeconds` pass or `isAbandoned` answers yes. The
    /// caller holds the session's `action.lock`, or is the keeper while the caller that holds it waits.
    public func exchange(
        _ command: DriverCommand, text: String? = nil, timeoutSeconds: TimeInterval,
        isAbandoned: () -> Bool = { false }
    ) throws -> DriverResponse {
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
            guard hasCopy else { throw makeExitedError() }
            guard !isAbandoned() else { throw LiveCopyError("The wait for the hidden copy was given up") }
            guard Date() < deadline else {
                throw LiveCopyError(
                    "The hidden copy did not answer within \(Int(timeoutSeconds)) s; end the session and start a new one")
            }
            Thread.sleep(forTimeInterval: Self.pollSeconds)
        }
    }

    /// The reply with the request's id among the complete lines of `replies`; a line still being written is left out.
    public static func findReply(to requestID: String, in replies: Data) -> DriverResponse? {
        let completeLines = replies.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).dropLast()
        return completeLines.lazy
            .compactMap { try? DriverJSON.decodeResponse(from: $0) }
            .first { $0.id == requestID }
    }

    private func makeExitedError() -> LiveCopyError {
        // Decoded leniently: the app's own logging goes there too, and one bad byte must not lose the reason.
        let log = String(decoding: (try? Data(contentsOf: harnessLog)) ?? Data(), as: UTF8.self)
        return LiveCopyError(
            CopyEnd.explanation(ofHarnessLog: log)
                ?? "The hidden copy of the app has exited" + Self.liveSessionExitedAdvice)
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
        guard writer >= 0 else { throw makeExitedError() }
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
            guard errno == EAGAIN, Date() < deadline else { throw makeExitedError() }
            Thread.sleep(forTimeInterval: Self.pollSeconds)
        }
    }
}
