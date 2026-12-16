import Foundation

/// When a session must end. Pure, so the keeper's loop can be tested with a fake clock.
enum SessionLimits {
    static let idleSeconds: TimeInterval = 120
    static let durationSeconds: TimeInterval = 20 * 60
    /// A session in the line for its resource gives up its place when nobody has polled it for this long.
    static let unpolledWaitSeconds: TimeInterval = 120
    /// The longest a session waits for its resource, counted from its request.
    static let lockWaitSeconds: TimeInterval = 20 * 60

    enum Decision: Equatable {
        case keepRunning
        case end(SessionEndReason)
    }

    /// A request to end (`session-end` or SIGTERM) wins over the limits, so a client that ends its session
    /// sees `ended_by_client`. The absolute limit wins over idleness.
    static func decide(
        now: Date,
        startedAt: Date,
        lastActivityAt: Date,
        isEndRequested: Bool,
        isTerminationRequested: Bool
    ) -> Decision {
        if isEndRequested || isTerminationRequested { return .end(.endedByClient) }
        if now.timeIntervalSince(startedAt) >= durationSeconds { return .end(.timeLimit) }
        if now.timeIntervalSince(lastActivityAt) >= idleSeconds { return .end(.idle) }
        return .keepRunning
    }
}
