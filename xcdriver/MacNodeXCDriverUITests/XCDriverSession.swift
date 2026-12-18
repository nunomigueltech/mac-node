import Foundation
import UICore
import XCDriverCore
import XCTest

/// Serves one UI session: takes requests from `<dir>/request.json`, runs each command on the app under test and
/// replies over loopback TCP. `mac-run` starts it with `MACNODE_XCDRIVER_DIR` and `MACNODE_XCDRIVER_MAX_SECONDS`
/// set, and ends it with `<dir>/stop`.
final class XCDriverSession: XCTestCase {
    private static let pollIntervalSeconds = 0.02

    /// The session keeps serving after XCUI records a failure instead of ending the test run.
    @MainActor
    func testServeSession() throws {
        continueAfterFailure = true
        let directory = try requiredEnvironment(DriverWire.directoryVariable)
        let maxSeconds = try XCTUnwrap(
            Double(try requiredEnvironment(DriverWire.maxSecondsVariable)),
            "\(DriverWire.maxSecondsVariable) is not a number of seconds")
        let deadline = Date().addingTimeInterval(maxSeconds)
        let requestPath = directory + "/" + DriverWire.requestFileName
        var lastSeenRequestData: Data?

        while isServing(directory: directory, until: deadline) {
            RunLoop.current.run(until: Date().addingTimeInterval(Self.pollIntervalSeconds))
            guard let data = FileManager.default.contents(atPath: requestPath), data != lastSeenRequestData else {
                continue
            }
            lastSeenRequestData = data
            let request: DriverRequest
            do {
                request = try DriverJSON.decodeRequest(from: data)
            } catch {
                NSLog("xcdriver: cannot read %@: %@", requestPath, "\(error)")
                answerUnreadableCommand(in: data)
                continue
            }
            let response = DriverCommandRunner.respond(to: request)
            do {
                try LoopbackReply.send(response, token: request.token, toPort: request.port)
            } catch {
                NSLog("xcdriver: cannot reply to request %@ on port %d: %@", request.id, Int(request.port), "\(error)")
            }
        }
    }

    /// A request that names the reply port and token but whose command this driver does not know comes from a newer
    /// `mac-run`; saying so ends the call at once instead of at its timeout.
    private func answerUnreadableCommand(in data: Data) {
        guard let header = try? DriverJSON.decodeRequestHeader(from: data) else { return }
        let response = DriverResponse(id: header.id, exitCode: 64, message: DriverWire.unknownCommandMessage)
        do {
            try LoopbackReply.send(response, token: header.token, toPort: header.port)
        } catch {
            NSLog("xcdriver: cannot reply to request %@ on port %d: %@", header.id, Int(header.port), "\(error)")
        }
    }

    private func requiredEnvironment(_ name: String) throws -> String {
        try XCTUnwrap(ProcessInfo.processInfo.environment[name], "\(name) is not set")
    }

    private func isServing(directory: String, until deadline: Date) -> Bool {
        var isDirectory: ObjCBool = false
        let directoryExists = FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory)
        let stopRequested = FileManager.default.fileExists(atPath: directory + "/" + DriverWire.stopFileName)
        return directoryExists && isDirectory.boolValue && !stopRequested && Date() < deadline
    }
}

/// Sends the token as one line, then the response as one line, to a listener on 127.0.0.1, and closes.
private enum LoopbackReply {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func send(_ response: DriverResponse, token: String, toPort port: UInt16) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw Failure(description: "socket: \(String(cString: strerror(errno)))") }
        defer { close(descriptor) }
        var noSigPipe: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw Failure(description: "connect: \(String(cString: strerror(errno)))") }

        let line = Data((token + "\n").utf8) + (try DriverJSON.encode(response)) + Data("\n".utf8)
        try line.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.send(descriptor, bytes.baseAddress! + sent, bytes.count - sent, 0)
                guard count > 0 else { throw Failure(description: "send: \(String(cString: strerror(errno)))") }
                sent += count
            }
        }
    }
}
