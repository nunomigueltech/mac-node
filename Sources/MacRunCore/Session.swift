import Foundation

/// Same syntax and generator as `JobID`, but a different kind of thing, so the two never mix.
public struct SessionID: Hashable, Sendable, Codable, CustomStringConvertible, Comparable {
    public let rawValue: String

    public init?(validating rawValue: String) {
        guard let jobSyntax = JobID(validating: rawValue) else { return nil }
        self.rawValue = jobSyntax.rawValue
    }

    public init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        guard let id = SessionID(validating: rawValue) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Invalid session id '\(rawValue)'")
            )
        }
        self = id
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func generate(now: Date) -> SessionID {
        SessionID(rawValue: JobID.generate(now: now).rawValue)
    }

    public var description: String { rawValue }

    public static func < (lhs: SessionID, rhs: SessionID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    private init(rawValue: String) {
        self.rawValue = rawValue
    }
}

public enum SessionTarget: String, Codable, Sendable, CaseIterable {
    case mac
    case ios

    var platform: Platform {
        switch self {
        case .mac: .macos
        case .ios: .iosSimulator
        }
    }
}

public enum SessionState: String, Codable, Sendable {
    case starting
    case active
    case ending
    case ended
}

public enum SessionEndReason: String, Codable, Sendable {
    case endedByClient = "ended_by_client"
    case idle
    case timeLimit = "time_limit"
    case startFailed = "start_failed"
    case keeperDied = "keeper_died"
}

public struct SessionRequest: Codable, Sendable, Equatable {
    public var target: SessionTarget
    public var appJobID: String
    public var device: String?
    public var client: ClientKind
    public var submittedAt: Date

    public init(target: SessionTarget, appJobID: String, device: String?, client: ClientKind, submittedAt: Date) {
        self.target = target
        self.appJobID = appJobID
        self.device = device
        self.client = client
        self.submittedAt = submittedAt
    }

    private enum CodingKeys: String, CodingKey {
        case target
        case appJobID = "app_job_id"
        case device
        case client
        case submittedAt = "submitted_at"
    }
}

/// The app under test. `pid` is set once the app runs on macOS.
public struct SessionApp: Codable, Sendable, Equatable {
    public var path: String
    public var bundleID: String
    public var executableName: String
    public var pid: Int32?

    public init(path: String, bundleID: String, executableName: String, pid: Int32? = nil) {
        self.path = path
        self.bundleID = bundleID
        self.executableName = executableName
        self.pid = pid
    }

    private enum CodingKeys: String, CodingKey {
        case path
        case bundleID = "bundle_id"
        case executableName = "executable_name"
        case pid
    }
}

public struct SessionSimulator: Codable, Sendable, Equatable {
    public var udid: String
    public var name: String
    public var model: String

    public init(udid: String, name: String, model: String) {
        self.udid = udid
        self.name = name
        self.model = model
    }
}

public enum AppearanceMode: String, Codable, Sendable, CaseIterable {
    case light
    case dark
}

/// The contents of `state.json`.
public struct SessionStatus: Codable, Sendable, Equatable {
    public var state: SessionState
    public var message: String
    public var updatedAt: Date
    public var startedAt: Date
    public var endsAt: Date?
    public var endReason: SessionEndReason?
    public var target: SessionTarget
    /// The resource lock the keeper holds: `mac-desktop` or a `sim-slot-<n>`.
    public var resource: String?
    public var app: SessionApp
    public var simulator: SessionSimulator?
    /// The number of the app data directory `home-<n>` in use (macOS).
    public var homeGeneration: Int?
    /// The appearance a `ui appearance` action chose for the macOS app; later launches keep it.
    public var appearance: AppearanceMode?

    public init(
        state: SessionState,
        message: String,
        updatedAt: Date,
        startedAt: Date,
        endsAt: Date? = nil,
        endReason: SessionEndReason? = nil,
        target: SessionTarget,
        resource: String? = nil,
        app: SessionApp,
        simulator: SessionSimulator? = nil,
        homeGeneration: Int? = nil,
        appearance: AppearanceMode? = nil
    ) {
        self.state = state
        self.message = message
        self.updatedAt = updatedAt
        self.startedAt = startedAt
        self.endsAt = endsAt
        self.endReason = endReason
        self.target = target
        self.resource = resource
        self.app = app
        self.simulator = simulator
        self.homeGeneration = homeGeneration
        self.appearance = appearance
    }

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
        case appearance
    }
}
