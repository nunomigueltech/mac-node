import Foundation
import LiveCopyCore

// `ui launch` and `ui terminate` of a live app are done by the session keeper: the copy is its child and it holds the
// copy's pipe. The call writes a request into the session's folder and waits for the result there.

/// Whether an app that was started again has the data it had before.
enum LiveData: String, Codable, Sendable {
    case kept, new
}

enum LiveAppChange: Codable, Sendable, Equatable {
    case launch(arguments: [String], isKeyboardNavigationOn: Bool? = nil)
    case terminate

    var name: String {
        switch self {
        case .launch: "launch"
        case .terminate: "terminate"
        }
    }
}

struct LiveAppRequest: Codable, Sendable, Equatable {
    var id = UUID().uuidString
    var change: LiveAppChange
    /// The keeper leaves a request alone that it sees only after this time.
    var expiresAt: Date
}

struct LiveAppResult: Codable, Sendable, Equatable {
    static let sessionEndingError = "The session is ending, so the app was not changed"
    static let killedNote = "The app did not quit and was killed, so what it saves on quitting may be lost"
    static let newDataNote = "The app was not seen to open the database it had before, so do not check what "
        + "survives a restart here. This is expected of a build without --kept-store support"
    /// For a copy that ended by itself with anything but a clean exit, during a quit or just before it.
    static func uncleanQuitNote(_ exit: String) -> String {
        "The app ended (\(exit)) without quitting cleanly, so what it saves on quitting may be lost"
    }

    /// The id of the request this answers.
    var id: String
    var error: String?
    var data: LiveData?
    var note: String?
}

extension SessionFiles {
    var liveAppRequest: URL { directory.appending(path: "app-request.json") }
    var liveAppResult: URL { directory.appending(path: "app-result.json") }
}

extension SessionStore {
    private static let requestLifetimeSeconds: TimeInterval = 10
    /// Longer than the keeper takes at its slowest, and shorter than the 50 s the VM waits for a `ui` call.
    private static let resultWaitSeconds = CopyWaits.slowestRestartSeconds + 5
    private static let resultPollSeconds: TimeInterval = 0.1

    /// Asks the keeper to change the app and waits for its answer. The caller holds the session's `action.lock`.
    /// Gives up as soon as the session ends, which must never wait for a caller that waits for it.
    func askKeeper(to change: LiveAppChange, of id: SessionID, now: Date) throws -> LiveAppResult {
        let request = LiveAppRequest(change: change, expiresAt: now.addingTimeInterval(Self.requestLifetimeSeconds))
        try ContractJSON.write(request, to: files(for: id).liveAppRequest)
        let deadline = Date().addingTimeInterval(Self.resultWaitSeconds)
        while true {
            // Asked before the result is read, so an answer written just before the end is still found.
            let state = try readStoredStatus(id).state
            let isEnding = isEndRequested(id) || !isKeeperAlive(id) || state != .active
            if let result = try? ContractJSON.read(LiveAppResult.self, from: files(for: id).liveAppResult),
                result.id == request.id
            {
                return result
            }
            guard !isEnding else { throw CommandLineError.invalidInput(LiveAppResult.sessionEndingError) }
            guard Date() < deadline else {
                throw CommandLineError.internalFailure(
                    "Session \(id) did not \(change.name) the app within \(Int(Self.resultWaitSeconds)) s; end it and start a new one")
            }
            Thread.sleep(forTimeInterval: Self.resultPollSeconds)
        }
    }

    func readLiveAppRequest(of id: SessionID) -> LiveAppRequest? {
        try? ContractJSON.read(LiveAppRequest.self, from: files(for: id).liveAppRequest)
    }

    func writeLiveAppResult(_ result: LiveAppResult, of id: SessionID) throws {
        try ContractJSON.write(result, to: files(for: id).liveAppResult)
    }
}
