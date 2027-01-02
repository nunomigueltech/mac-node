import Foundation

/// Same syntax and generator as `JobID`, but a different kind of thing, so the two never mix.
struct SessionID: Hashable, Sendable, Codable, CustomStringConvertible, Comparable {
    let rawValue: String

    init?(validating rawValue: String) {
        guard let jobSyntax = JobID(validating: rawValue) else { return nil }
        self.rawValue = jobSyntax.rawValue
    }

    init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        guard let id = SessionID(validating: rawValue) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Invalid session id '\(rawValue)'")
            )
        }
        self = id
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    static func generate(now: Date) -> SessionID {
        SessionID(rawValue: JobID.generate(now: now).rawValue)
    }

    var description: String { rawValue }

    static func < (lhs: SessionID, rhs: SessionID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    private init(rawValue: String) {
        self.rawValue = rawValue
    }
}

enum SessionTarget: String, Codable, Sendable, CaseIterable {
    case mac
    case ios
    /// A hidden copy of a macOS app, which several sessions can run at once without the shared desktop.
    case live

    var platform: Platform {
        switch self {
        case .mac, .live: .macos
        case .ios: .iosSimulator
        }
    }

    /// The platforms of the app jobs a session of this target can run. A live copy also takes a Catalyst build.
    var appPlatforms: [Platform] {
        self == .live ? [platform, .macCatalyst] : [platform]
    }
}

enum SessionState: String, Codable, Sendable {
    case starting
    /// In the line for a resource that someone else holds.
    case waiting
    case active
    case ending
    case ended
}

enum SessionEndReason: String, Codable, Sendable {
    case endedByClient = "ended_by_client"
    case idle
    case timeLimit = "time_limit"
    case startFailed = "start_failed"
    case keeperDied = "keeper_died"
    case appExited = "app_exited"

    /// The human-readable `message` recorded when a session ends for this reason.
    func message(under timeouts: SessionLimits.Timeouts = .standard) -> String {
        switch self {
        case .endedByClient: "Ended by the client"
        case .idle: "No activity for \(Int(timeouts.idleSeconds)) s"
        case .timeLimit: "Reached the \(Int(timeouts.durationSeconds / 60)) minute limit"
        case .appExited: "The live app exited; start a new session"
        case .startFailed: "The session could not start"
        case .keeperDied: "Session keeper exited without finishing"
        }
    }
}

/// What carries out the UI actions of a macOS session.
enum SessionDriver: String, Codable, Sendable, CaseIterable {
    /// The XCTest driver: no privacy grants, started and stopped by the keeper.
    case xctest
    /// `macui`: needs its Accessibility and Screen Recording grants.
    case macui
}

struct SessionRequest: Codable, Sendable, Equatable {
    var target: SessionTarget
    var appJobID: String
    var device: String?
    /// Set for macOS sessions only.
    var driver: SessionDriver?
    /// The prepared data a live session's app starts with; without one it starts with an empty store.
    var fixture: String? = nil
    /// Whether a live session's app first starts with keyboard navigation on; without one it does not.
    var isKeyboardNavigationOn: Bool? = nil
    var client: ClientKind
    var submittedAt: Date

    private enum CodingKeys: String, CodingKey {
        case target
        case appJobID = "app_job_id"
        case device
        case driver
        case fixture
        case isKeyboardNavigationOn = "is_keyboard_navigation_on"
        case client
        case submittedAt = "submitted_at"
    }
}

/// The app under test. `pid` is set once the app runs on macOS.
struct SessionApp: Codable, Sendable, Equatable {
    var path: String
    var bundleID: String
    var executableName: String
    var pid: Int32?

    private enum CodingKeys: String, CodingKey {
        case path
        case bundleID = "bundle_id"
        case executableName = "executable_name"
        case pid
    }
}

struct SessionSimulator: Codable, Sendable, Equatable {
    var udid: String
    var name: String
    var model: String
}

/// The contents of `state.json`.
struct SessionStatus: Codable, Sendable, Equatable {
    var state: SessionState
    var message: String
    var updatedAt: Date
    var startedAt: Date
    var endsAt: Date?
    var endReason: SessionEndReason?
    var target: SessionTarget
    /// The resource lock the keeper holds: `mac-desktop` or a `sim-slot-<n>`.
    var resource: String?
    var app: SessionApp
    var simulator: SessionSimulator?
    /// The number of the app data directory `home-<n>` in use (macOS).
    var homeGeneration: Int?
    /// The names of the locks the session waits for; set only in state `waiting`.
    var waitingFor: [String]?
    /// Something the client should know about the session, set once at its start.
    var note: String?

    private enum CodingKeys: String, CodingKey {
        case state
        case message
        case updatedAt = "updated_at"
        case startedAt = "started_at"
        case endsAt = "ends_at"
        case endReason = "end_reason"
        case target
        case resource
        case app
        case simulator
        case homeGeneration = "home_generation"
        case waitingFor = "waiting_for"
        case note
    }
}
