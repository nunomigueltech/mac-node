import Darwin
import Foundation
import Security
import UICore
import XCDriverCore

/// Sends commands to the XCTest driver that serves one session and reads its answers. A command is a request file
/// in the driver's folder, written for one call and removed after it; the driver answers by connecting to a
/// loopback port that this call listens on and starting with the call's random token.
struct XCTestDriverClient: Sendable {
    static let replyTimeoutSeconds: TimeInterval = 60
    /// What every failure of the driver, at start or in an action, tells the client to do.
    static let fallbackAdvice =
        "The XCTest driver failed; end this session and start a new one with driver \"macui\" "
        + "(it needs macui's Accessibility and Screen Recording grants, given at the Mac)."
    private static let tokenByteCount = 32
    fileprivate static let maxReplyBytes = 128 * 1024 * 1024

    /// The driver could not be reached or its answer cannot be trusted; `description` says why.
    struct TransportFailure: Error, CustomStringConvertible {
        let description: String
    }

    /// Where the request goes, in the driver's folder.
    let requestFile: URL

    private var pendingRequestFile: URL { requestFile.appendingPathExtension("tmp") }

    /// Runs `command` and returns the driver's answer, whatever its exit code is. A driver that does not answer in
    /// time and a broken connection are internal failures (exit 70).
    func run(_ command: DriverCommand) throws -> DriverResponse {
        do {
            return try exchange(command)
        } catch let failure as TransportFailure {
            throw CommandLineError.internalFailure("\(failure.description). \(Self.fallbackAdvice)")
        }
    }

    /// Sends one request and returns the driver's answer.
    func exchange(_ command: DriverCommand, replyTimeoutSeconds: TimeInterval? = nil) throws -> DriverResponse {
        let timeoutSeconds = replyTimeoutSeconds ?? Self.replyTimeoutSeconds
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        let listener = try LoopbackListener.open(timeoutSeconds: timeoutSeconds)
        let request = DriverRequest(id: UUID().uuidString, port: listener.port, token: try Self.makeToken(), command: command)
        try writeRequestFile(request)
        defer { removeRequestFiles() }
        return try Self.decodeReply(try listener.receiveReply(before: deadline), for: request)
    }

    /// The reply is the request's token on one line, then the response on the next.
    static func decodeReply(_ reply: Data, for request: DriverRequest) throws -> DriverResponse {
        guard let tokenEnd = reply.firstIndex(of: UInt8(ascii: "\n")) else {
            throw TransportFailure(description: "The XCTest driver's reply has no token line")
        }
        guard reply[..<tokenEnd] == Data(request.token.utf8) else {
            throw TransportFailure(description: "The reply on the driver's port did not carry this request's token and was not used")
        }
        let response: DriverResponse
        do {
            response = try DriverJSON.decodeResponse(from: reply[reply.index(after: tokenEnd)...])
        } catch {
            throw TransportFailure(description: "Cannot read the XCTest driver's reply: \(describeForUser(error))")
        }
        guard response.id == request.id else {
            throw TransportFailure(description: "The XCTest driver answered request \(response.id), not \(request.id)")
        }
        return response
    }

    static func makeToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: tokenByteCount)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw TransportFailure(description: "Cannot make a random token")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Written to a temporary name and renamed, so the driver never reads half of it. Readable by the owner only.
    private func writeRequestFile(_ request: DriverRequest) throws {
        let data = try DriverJSON.encode(request)
        try? FileManager.default.removeItem(at: pendingRequestFile)
        guard
            FileManager.default.createFile(
                atPath: pendingRequestFile.path, contents: data, attributes: [.posixPermissions: 0o600])
        else {
            throw TransportFailure(description: "Cannot write \(pendingRequestFile.path)")
        }
        guard rename(pendingRequestFile.path, requestFile.path) == 0 else {
            throw TransportFailure(
                description: "Cannot move \(pendingRequestFile.path) to \(requestFile.path): \(String(cString: strerror(errno)))")
        }
    }

    private func removeRequestFiles() {
        try? FileManager.default.removeItem(at: requestFile)
        try? FileManager.default.removeItem(at: pendingRequestFile)
    }
}

/// A listening socket on 127.0.0.1 and a port the system chose.
private final class LoopbackListener {
    let port: UInt16
    private let descriptor: Int32
    private let timeoutSeconds: TimeInterval

    private init(descriptor: Int32, port: UInt16, timeoutSeconds: TimeInterval) {
        self.descriptor = descriptor
        self.port = port
        self.timeoutSeconds = timeoutSeconds
    }

    deinit { close(descriptor) }

    static func open(timeoutSeconds: TimeInterval) throws -> LoopbackListener {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw failure("create a socket") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let isBound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var boundAddress = sockaddr_in()
        var boundAddressSize = socklen_t(MemoryLayout<sockaddr_in>.size)
        let hasPort = withUnsafeMutablePointer(to: &boundAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &boundAddressSize) }
        }
        guard isBound == 0, hasPort == 0, listen(descriptor, 1) == 0 else {
            let problem = failure("listen on 127.0.0.1")
            close(descriptor)
            throw problem
        }
        return LoopbackListener(
            descriptor: descriptor, port: UInt16(bigEndian: boundAddress.sin_port), timeoutSeconds: timeoutSeconds)
    }

    /// Accepts one connection and reads it until the driver closes it.
    func receiveReply(before deadline: Date) throws -> Data {
        try waitUntilReadable(descriptor, before: deadline)
        let connection = accept(descriptor, nil, nil)
        guard connection >= 0 else { throw Self.failure("accept the driver's connection") }
        defer { close(connection) }

        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            try waitUntilReadable(connection, before: deadline)
            let count = read(connection, &buffer, buffer.count)
            if count == 0 { return reply }
            guard count > 0 else {
                if errno == EINTR { continue }
                throw Self.failure("read the driver's reply")
            }
            reply.append(buffer, count: count)
            guard reply.count <= XCTestDriverClient.maxReplyBytes else {
                throw XCTestDriverClient.TransportFailure(description: "The XCTest driver's reply is larger than the allowed size")
            }
        }
    }

    private func waitUntilReadable(_ readDescriptor: Int32, before deadline: Date) throws {
        while true {
            let remainingMilliseconds = Int32(clamping: Int((deadline.timeIntervalSinceNow * 1000).rounded(.up)))
            guard remainingMilliseconds > 0 else {
                throw XCTestDriverClient.TransportFailure(
                    description: "The XCTest driver did not answer within \(Int(timeoutSeconds)) s")
            }
            var pollRequest = pollfd(fd: readDescriptor, events: Int16(POLLIN), revents: 0)
            let readyCount = poll(&pollRequest, 1, remainingMilliseconds)
            if readyCount > 0 { return }
            if readyCount < 0 && errno != EINTR { throw Self.failure("wait for the driver") }
        }
    }

    private static func failure(_ action: String) -> XCTestDriverClient.TransportFailure {
        XCTestDriverClient.TransportFailure(description: "Cannot \(action): \(String(cString: strerror(errno)))")
    }
}
