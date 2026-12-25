import Foundation

/// When a session must end. Pure, so the keeper's loop can be tested with a fake clock.
enum SessionLimits {
    static let idleSeconds: TimeInterval = 120
    static let durationSeconds: TimeInterval = 20 * 60
    /// A session in the line for its resource gives up its place when nobody has polled it for this long.
    static let unpolledWaitSeconds = idleSeconds
    /// The longest a session waits for its resource, counted from its request: the jobs' default lock wait.
    static let lockWaitSeconds = TimeInterval(CommandParser.defaultLockWaitSeconds)

    /// How long a session may be idle and may last at all.
    struct Timeouts: Equatable {
        let idleSeconds: TimeInterval
        let durationSeconds: TimeInterval

        static let standard = Timeouts(idleSeconds: SessionLimits.idleSeconds, durationSeconds: SessionLimits.durationSeconds)
        /// A live session holds no shared desktop, so it may stay longer.
        private static let live = Timeouts(idleSeconds: 15 * 60, durationSeconds: 2 * 60 * 60)

        static func of(_ target: SessionTarget) -> Timeouts {
            guard target == .live else { return standard }
            #if DEBUG
                // Lets a test on the Mac see the idle limit end a session.
                if let text = ProcessInfo.processInfo.environment["MACNODE_DEV_LIVE_IDLE_SECONDS"], let seconds = Double(text) {
                    return Timeouts(idleSeconds: seconds, durationSeconds: live.durationSeconds)
                }
            #endif
            return live
        }
    }

    enum Decision: Equatable {
        case keepRunning
        case end(SessionEndReason)
        /// A waiting session ends with `start_failed`; the keeper words the message, which names the lock.
        case giveUp(GiveUpReason)
    }

    enum GiveUpReason: Equatable {
        case nobodyPolled
        case waitedTooLong
    }

    /// A request to end (`session-end` or SIGTERM) wins over the limits, so a client that ends its session
    /// sees `ended_by_client`. The absolute limit wins over idleness.
    static func decide(
        now: Date,
        startedAt: Date,
        lastActivityAt: Date,
        isEndRequested: Bool,
        isTerminationRequested: Bool,
        timeouts: Timeouts = .standard
    ) -> Decision {
        if isEndRequested || isTerminationRequested { return .end(.endedByClient) }
        if now.timeIntervalSince(startedAt) >= timeouts.durationSeconds { return .end(.timeLimit) }
        if now.timeIntervalSince(lastActivityAt) >= timeouts.idleSeconds { return .end(.idle) }
        return .keepRunning
    }

    /// The rules of a session that waits in the line for its resource. A request to end wins over the limits.
    static func decideWhileWaiting(
        now: Date,
        submittedAt: Date,
        lastPollAt: Date,
        isEndRequested: Bool,
        isTerminationRequested: Bool
    ) -> Decision {
        if isEndRequested || isTerminationRequested { return .end(.endedByClient) }
        if now.timeIntervalSince(submittedAt) >= lockWaitSeconds { return .giveUp(.waitedTooLong) }
        if now.timeIntervalSince(lastPollAt) >= unpolledWaitSeconds { return .giveUp(.nobodyPolled) }
        return .keepRunning
    }
}
