import Foundation

/// A session that is active, with its `action.lock` held by the caller until `release()` (or until the
/// value is dropped). Every `ui` action works on one of these.
struct ActiveSession {
    let id: SessionID
    let request: SessionRequest
    let status: SessionStatus
    let files: SessionFiles
    let store: SessionStore
    private let actionLock: HeldLock

    fileprivate init(
        id: SessionID, request: SessionRequest, status: SessionStatus, store: SessionStore, actionLock: HeldLock
    ) {
        self.id = id
        self.request = request
        self.status = status
        self.files = store.files(for: id)
        self.store = store
        self.actionLock = actionLock
    }

    func release() {
        actionLock.release()
    }
}

/// Turns a session id into an `ActiveSession` for one action: waits for a starting session, refuses an
/// ended one, serialises actions on `action.lock` and counts the call as activity.
struct ActiveSessionResolver {
    static let defaultStartWaitSeconds: TimeInterval = 20
    static let defaultActionLockWaitSeconds: TimeInterval = 10
    static let defaultPollSeconds: TimeInterval = 0.5

    let store: SessionStore
    let clock: @Sendable () -> Date
    var startWaitSeconds = Self.defaultStartWaitSeconds
    var actionLockWaitSeconds = Self.defaultActionLockWaitSeconds
    var pollSeconds = Self.defaultPollSeconds

    /// Throws `.busy` (exit 75) while the session is still starting after `startWaitSeconds`, or while another
    /// action holds `action.lock` past `actionLockWaitSeconds`; `.invalidInput` (exit 65) for an ended session.
    func resolve(_ id: SessionID) throws -> ActiveSession {
        try waitUntilActive(id)
        let actionLock = try takeActionLock(for: id)
        do {
            let status = try store.readStatus(id, now: clock())
            guard status.state == .active else { throw makeInactiveError(id, status) }
            try store.touchActivity(id, now: clock())
            return ActiveSession(
                id: id, request: try store.readRequest(id), status: status, store: store, actionLock: actionLock)
        } catch {
            actionLock.release()
            throw error
        }
    }

    private func waitUntilActive(_ id: SessionID) throws {
        let deadline = Date().addingTimeInterval(startWaitSeconds)
        while true {
            let status = try store.readStatus(id, now: clock())
            switch status.state {
            case .active: return
            case .ending, .ended: throw makeInactiveError(id, status)
            case .starting:
                let secondsLeft = deadline.timeIntervalSinceNow
                guard secondsLeft > 0 else { throw CommandLineError.busy("Session \(id) is still starting") }
                Thread.sleep(forTimeInterval: min(pollSeconds, secondsLeft))
            }
        }
    }

    private func takeActionLock(for id: SessionID) throws -> HeldLock {
        let client = try store.readRequest(id).client
        do {
            return try LockAcquisition.acquireFirst(
                of: [store.actionLock(for: id)],
                holder: LockHolder(sessionID: id.rawValue, client: client, since: clock()),
                deadline: Date().addingTimeInterval(actionLockWaitSeconds),
                pollInterval: pollSeconds,
                onWaiting: { _, _ in })
        } catch LockError.timedOut {
            throw CommandLineError.busy("Another action is running in session \(id)")
        }
    }

    private func makeInactiveError(_ id: SessionID, _ status: SessionStatus) -> CommandLineError {
        if status.state == .ending { return .invalidInput("Session \(id) is ending") }
        return .invalidInput("Session \(id) ended: \(status.endReason?.rawValue ?? "unknown reason")")
    }
}
