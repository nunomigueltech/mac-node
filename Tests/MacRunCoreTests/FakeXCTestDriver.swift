import Darwin
import Foundation
import UICore
import XCDriverCore

@testable import MacRunCore

/// Plays the XCTest driver: answers each new `request.json` in `directory` over loopback, as the real driver does.
final class FakeXCTestDriver: @unchecked Sendable {
    typealias Responder = @Sendable (DriverRequest) -> DriverResponse

    private let directory: URL
    private let tokenSent: (@Sendable (DriverRequest) -> String)
    private let respond: Responder
    private let stateLock = NSLock()
    private var isStopped = false
    private var handledIDs: Set<String> = []
    private var receivedRequests: [DriverRequest] = []
    private var permissionsOfRequestFiles: [Int] = []

    /// `token` is what the fake sends first; it defaults to the request's own token.
    init(
        directory: URL, respond: @escaping Responder = { DriverResponse(id: $0.id) },
        token: (@Sendable (DriverRequest) -> String)? = nil
    ) {
        self.directory = directory
        self.tokenSent = token ?? { $0.token }
        self.respond = respond
    }

    var requests: [DriverRequest] { stateLock.withLock { receivedRequests } }
    /// The permission bits of `request.json` when the fake first saw each request.
    var requestFilePermissions: [Int] { stateLock.withLock { permissionsOfRequestFiles } }

    func start() {
        Thread.detachNewThread { [self] in
            while !stateLock.withLock({ isStopped }) {
                serveNewRequest()
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
    }

    func stop() {
        stateLock.withLock { isStopped = true }
    }

    private func serveNewRequest() {
        let file = directory.appending(path: DriverWire.requestFileName)
        guard let data = FileManager.default.contents(atPath: file.path),
            let request = try? DriverJSON.decodeRequest(from: data),
            stateLock.withLock({ handledIDs.insert(request.id).inserted })
        else { return }
        let permissions = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.posixPermissions] as? Int
        stateLock.withLock {
            receivedRequests.append(request)
            permissionsOfRequestFiles.append(permissions ?? -1)
        }
        let response = respond(request)
        guard let json = try? DriverJSON.encode(response) else { return }
        Self.send(Data((tokenSent(request) + "\n").utf8) + json + Data("\n".utf8), toPort: request.port)
    }

    private static func send(_ bytes: Data, toPort port: UInt16) {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let isConnected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard isConnected == 0 else { return }
        bytes.withUnsafeBytes { buffer in
            var sentCount = 0
            while sentCount < buffer.count {
                let count = write(descriptor, buffer.baseAddress! + sentCount, buffer.count - sentCount)
                guard count > 0 else { return }
                sentCount += count
            }
        }
    }
}
