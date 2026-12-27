import Foundation
import Testing
import UICore

@testable import MacRunCore

private let otherJob = "20261214-080000-deadbe"

/// The text a scripted reaction saw, kept for the test to assert on.
private final class ObservedText: @unchecked Sendable {
    private let stateLock = NSLock()
    private var recorded: String?

    var value: String? { stateLock.withLock { recorded } }

    func record(_ text: String) {
        stateLock.withLock { recorded = text }
    }
}

/// The session status a scripted reaction saw, kept for the test to assert on.
private final class ObservedStatus: @unchecked Sendable {
    private let stateLock = NSLock()
    private var recorded: SessionStatus?

    var value: SessionStatus? { stateLock.withLock { recorded } }

    func record(_ status: SessionStatus?) {
        stateLock.withLock { recorded = status }
    }
}

/// Counts the keeper's one-second ticks and runs scripted reactions on chosen ticks.
private final class TickScript: @unchecked Sendable {
    private let stateLock = NSLock()
    private var tickCount = 0
    private var reactions: [Int: () -> Void] = [:]

    func on(tick: Int, _ reaction: @escaping () -> Void) {
        stateLock.withLock { reactions[tick] = reaction }
    }

    func tick() {
        let reaction = stateLock.withLock {
            tickCount += 1
            return reactions[tickCount]
        }
        reaction?()
    }

    var ticks: Int { stateLock.withLock { tickCount } }
}

struct SessionKeeperTests {
    private func finalStatus(_ environment: SessionTestEnvironment, _ id: SessionID) throws -> SessionStatus {
        try environment.store.readStoredStatus(id)
    }

    // MARK: macOS

    @Test func endsAnIdleMacSessionAfterTwoMinutesAndStopsTheApp() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let script = TickScript()
        let keeper = environment.makeKeeper(onSleep: script.tick)

        #expect(keeper.run(id) == 0)

        let status = try finalStatus(environment, id)
        #expect(status.state == .ended)
        #expect(status.endReason == .idle)
        #expect(status.resource == "mac-desktop")
        #expect(status.app.pid == 4321)
        #expect(status.homeGeneration == 1)
        #expect(status.startedAt == sessionTestStart)
        #expect(status.endsAt == sessionTestStart.addingTimeInterval(1200))
        #expect(script.ticks == 120)
        let log = try String(contentsOf: environment.store.files(for: id).log, encoding: .utf8)
        #expect(log.contains("[mac-run] Took mac-desktop at "))
    }

    @Test func launchesAndTerminatesTheAppThroughMacUIWithTimeouts() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let files = environment.store.files(for: id)
        let appCopy = files.appCopy(named: "Fixture.app")

        _ = environment.makeKeeper().run(id)

        let launches = environment.tools.calls(of: "macui launch")
        #expect(launches.map(\.executable) == ["/opt/test-bin/macui"])
        #expect(launches.map(\.arguments) == [[
            "launch", "--app", appCopy.path, "--home", files.homeDirectory(generation: 1).path,
            "--output-log", files.appOutputLog.path,
        ]])
        #expect(launches.map(\.timeoutSeconds) == [30])
        let terminations = environment.tools.calls(of: "macui terminate")
        #expect(terminations.map(\.arguments) == [[
            "terminate", "--pid", "4321", "--bundle-id", "dev.macnode.fixture", "--app-path", appCopy.path,
        ]])
        #expect(terminations.map(\.timeoutSeconds) == [15])
    }

    @Test func preparesTheDesktopAfterTheMacLaunchAndLogsItInTheSessionLog() throws {
        let environment = try SessionTestEnvironment()
        environment.desktop.setApps([makeDesktopApp("Terminal", pid: 996)])
        let id = try environment.createSession(target: .mac)

        _ = environment.makeKeeper().run(id)

        let events = environment.events.events
        #expect(Array(events.drop { $0 != "macui launch" }.prefix(5)) == ["macui launch", "hide 996", "pause", "activate 4321", "window check 4321"])
        let log = try String(contentsOf: environment.store.files(for: id).log, encoding: .utf8)
        #expect(log.contains("[mac-run] Hid Terminal (pid 996)"))
    }

    @Test func runsAMacSessionFromACopyOfTheAppOnTheInternalDisk() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let files = environment.store.files(for: id)
        let appCopy = files.appCopy(named: "Fixture.app")
        let appPathWhileRunning = ObservedText()
        let store = environment.store
        let script = TickScript()
        script.on(tick: 1) { appPathWhileRunning.record((try? store.readStoredStatus(id))?.app.path ?? "") }

        _ = environment.makeKeeper(onSleep: script.tick).run(id)

        #expect(environment.tools.calls(of: homebrewRsyncPath).map(\.arguments) == [[
            "-a", "--delete", sessionTestApp.path + "/", appCopy.path + "/",
        ]])
        #expect(appPathWhileRunning.value == appCopy.path)
        #expect(files.internalDirectory.path.hasPrefix(environment.paths.stageRoot.path + "/sessions/"))
        #expect(files.appOutputLog.deletingLastPathComponent().path == files.internalDirectory.path)
    }

    @Test func endsAsStartFailedNamingTheAppWhenCopyingItFails() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        environment.tools.fail(homebrewRsyncPath, exitStatus: 23, standardError: "No space left on device")

        _ = environment.makeKeeper().run(id)

        let status = try finalStatus(environment, id)
        #expect(status.endReason == .startFailed)
        #expect(status.message.contains(sessionTestApp.path))
        #expect(status.message.contains("No space left on device"))
        #expect(environment.tools.calls(of: "macui launch").isEmpty)
    }

    @Test(arguments: [SessionTarget.mac, SessionTarget.ios])
    func deletesTheInternalFolderOfTheSessionAtTheEnd(target: SessionTarget) throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: target, device: target == .ios ? "iphone" : nil)
        let files = environment.store.files(for: id)
        let store = environment.store
        let script = TickScript()
        let wasThereWhileRunning = ObservedText()
        script.on(tick: 1) {
            wasThereWhileRunning.record(String(FileManager.default.fileExists(atPath: files.internalDirectory.path)))
            try? store.requestEnd(id)
        }

        #expect(environment.makeKeeper(onSleep: script.tick).run(id) == 0)

        #expect(wasThereWhileRunning.value == "true")
        #expect(!FileManager.default.fileExists(atPath: files.internalDirectory.path))
        #expect(FileManager.default.fileExists(atPath: files.directory.path))
    }

    @Test func holdsBothLocksWhileActiveAndReleasesThemAtTheEnd() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac, client: .ci)
        let observations = ObservationBox()
        let store = environment.store
        let locks = environment.locks
        let script = TickScript()
        script.on(tick: 3) {
            observations.record(
                isKeeperAlive: store.isKeeperAlive(id),
                resourceHolder: LockAcquisition.currentHolder(of: locks.lock(for: .macDesktop)),
                sessionHolder: LockAcquisition.currentHolder(of: store.sessionLock(for: id)),
                state: try? store.readStoredStatus(id))
        }
        let keeper = environment.makeKeeper(onSleep: script.tick)

        _ = keeper.run(id)

        let observed = try #require(observations.value)
        #expect(observed.isKeeperAlive)
        #expect(observed.resourceHolder?.owner == .session(id: id.rawValue))
        #expect(observed.resourceHolder?.client == .ci)
        #expect(observed.sessionHolder?.owner == .session(id: id.rawValue))
        #expect(observed.state?.state == .active)
        #expect(!store.isKeeperAlive(id))
        #expect(!LockAcquisition.isHeld(locks.lock(for: .macDesktop)))
    }

    @Test func releasesTheResourceBeforeTheEndedStateCanBeSeen() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let store = environment.store
        let locks = environment.locks
        let lastObservationWhileEnding = ObservationBox()
        let clock = environment.clock
        // The keeper reads the clock right before it writes each state, so the last read made while the stored
        // state is still `ending` happens just before `ended` is written.
        let keeper = SessionKeeper(
            paths: environment.paths,
            now: {
                if try! store.readStoredStatus(id).state == .ending {
                    lastObservationWhileEnding.record(
                        isKeeperAlive: store.isKeeperAlive(id),
                        resourceHolder: LockAcquisition.currentHolder(of: locks.lock(for: .macDesktop)),
                        sessionHolder: nil, state: nil)
                }
                return clock.now
            },
            sleep: { clock.advance(by: $0) }, isTerminationRequested: { true },
            appControl: environment.appControl, simulatorPool: environment.pool,
            liveCopies: environment.liveCopies, actionLockWaitSeconds: 0.2)

        _ = keeper.run(id)

        let observed = try #require(lastObservationWhileEnding.value)
        #expect(observed.isKeeperAlive)  // session.lock is still held
        #expect(observed.resourceHolder == nil)
        #expect(try finalStatus(environment, id).state == .ended)
    }

    @Test func activityExtendsTheIdleDeadline() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let store = environment.store
        let clock = environment.clock
        let script = TickScript()
        script.on(tick: 100) { try? store.touchActivity(id, now: clock.now) }

        _ = environment.makeKeeper(onSleep: script.tick).run(id)

        #expect(try finalStatus(environment, id).endReason == .idle)
        #expect(script.ticks == 220)
    }

    @Test func endsAtTheTimeLimitEvenWithConstantActivity() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let store = environment.store
        let clock = environment.clock
        let keeper = environment.makeKeeper(onSleep: { try? store.touchActivity(id, now: clock.now) })

        _ = keeper.run(id)

        let status = try finalStatus(environment, id)
        #expect(status.endReason == .timeLimit)
        #expect(clock.now == sessionTestStart.addingTimeInterval(1200))
    }

    @Test func endsWhenTheClientRequestsIt() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let store = environment.store
        let script = TickScript()
        script.on(tick: 5) { try? store.requestEnd(id) }

        _ = environment.makeKeeper(onSleep: script.tick).run(id)

        let status = try finalStatus(environment, id)
        #expect(status.endReason == .endedByClient)
        #expect(status.message == "Ended by the client")
        #expect(script.ticks == 5)
    }

    @Test func endsAsRequestedByTheClientOnSIGTERM() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let script = TickScript()
        let keeper = environment.makeKeeper(isTerminationRequested: { script.ticks >= 7 }, onSleep: script.tick)

        _ = keeper.run(id)

        #expect(try finalStatus(environment, id).endReason == .endedByClient)
        #expect(script.ticks == 7)
    }

    @Test func doesNotStartTheAppWhenEndWasRequestedBeforeTheKeeperRan() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        try environment.store.requestEnd(id)

        #expect(environment.makeKeeper().run(id) == 0)

        #expect(try finalStatus(environment, id).endReason == .endedByClient)
        #expect(environment.tools.calls.isEmpty)
        #expect(!LockAcquisition.isHeld(environment.locks.lock(for: .macDesktop)))
    }

    @Test func leavesASessionThatWasAlreadyEndedAlone() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        var status = try finalStatus(environment, id)
        status.state = .ended
        status.endReason = .keeperDied
        try environment.store.writeStatus(status, for: id)

        #expect(environment.makeKeeper().run(id) == 0)

        #expect(try finalStatus(environment, id) == status)
        #expect(environment.tools.calls.isEmpty)
    }

    // MARK: Waiting in the line

    /// Touches the session's `activity` file on each of `ticks`, like a client that polls it.
    private func poll(_ id: SessionID, on ticks: [Int], script: TickScript, in environment: SessionTestEnvironment) {
        let store = environment.store
        let clock = environment.clock
        for tick in ticks {
            script.on(tick: tick) { try? store.touchActivity(id, now: clock.now) }
        }
    }

    @Test(arguments: [("com.carrelwriter", true), ("dev.macnode.fixture", false)])
    func pointsAWaitingDesktopSessionToTargetLiveOnlyForCarrelWriter(bundleID: String, hasHint: Bool) throws {
        let environment = try SessionTestEnvironment()
        var app = sessionTestApp
        app.bundleID = bundleID
        let id = try environment.createSession(target: .mac, app: app)
        let held = try environment.holdResource(.macDesktop, as: LockHolder(jobID: otherJob, client: .ci, since: sessionTestStart))
        defer { held.release() }
        let store = environment.store
        let waitingStatus = ObservedStatus()
        let script = TickScript()
        script.on(tick: 1) { waitingStatus.record(try? store.readStoredStatus(id)) }
        script.on(tick: 2) { try? store.requestEnd(id) }

        _ = environment.makeKeeper(onSleep: script.tick).run(id)

        let message = try #require(waitingStatus.value).message
        let hint = " For Carrel Writer, end this and start target live unless you need the real desktop."
        #expect(message.hasSuffix("…\(hasHint ? hint : "")"))
    }

    @Test func waitsForAHeldResourceAndTakesItWhenTheHolderReleasesIt() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let holder = LockHolder(jobID: otherJob, client: .ci, since: sessionTestStart)
        let held = try environment.holdResource(.macDesktop, as: holder)
        defer { held.release() }
        let store = environment.store
        let waitingStatus = ObservedStatus()
        let script = TickScript()
        script.on(tick: 1) { waitingStatus.record(try? store.readStoredStatus(id)) }
        script.on(tick: 30) { held.release() }
        script.on(tick: 40) { try? store.requestEnd(id) }

        #expect(environment.makeKeeper(onSleep: script.tick).run(id) == 0)

        let seenWhileWaiting = try #require(waitingStatus.value)
        #expect(seenWhileWaiting.state == .waiting)
        #expect(seenWhileWaiting.message == "Waiting for mac-desktop: 1st in line; held by \(holder.summary)…")
        #expect(seenWhileWaiting.waitingFor == ["mac-desktop"])
        #expect(seenWhileWaiting.resource == nil)
        let status = try finalStatus(environment, id)
        #expect(status.resource == "mac-desktop")
        #expect(status.waitingFor == nil)
        #expect(status.endReason == .endedByClient)
    }

    @Test func startsTheIdleAndTimeLimitsWhenTheResourceIsTakenNotWhenTheSessionWasRequested() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let held = try environment.holdResource(
            .macDesktop, as: LockHolder(jobID: otherJob, client: .ci, since: sessionTestStart))
        defer { held.release() }
        let script = TickScript()
        poll(id, on: [40, 80], script: script, in: environment)
        script.on(tick: 100) { held.release() }

        #expect(environment.makeKeeper(onSleep: script.tick).run(id) == 0)

        let status = try finalStatus(environment, id)
        #expect(status.endReason == .idle)
        #expect(status.startedAt == sessionTestStart.addingTimeInterval(100))
        #expect(status.endsAt == sessionTestStart.addingTimeInterval(1300))
        #expect(script.ticks == 220)
    }

    @Test func staysBehindACiJobWaitingForTheSameResourceAndTakesItWhenTheJobLeavesTheLine() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let ciJobRunner = try environment.addWaitingJob(otherJob, client: .ci, waitingFor: ["mac-desktop"])
        defer { ciJobRunner.release() }
        let store = environment.store
        let locks = environment.locks
        let waitingStatus = ObservedStatus()
        let resourceWasFree = ObservedText()
        let script = TickScript()
        script.on(tick: 3) {
            waitingStatus.record(try? store.readStoredStatus(id))
            resourceWasFree.record(LockAcquisition.isHeld(locks.lock(for: .macDesktop)) ? "held" : "free")
        }
        script.on(tick: 5) { try? environment.finishJob(otherJob) }
        script.on(tick: 8) { try? store.requestEnd(id) }

        _ = environment.makeKeeper(onSleep: script.tick).run(id)

        #expect(resourceWasFree.value == "free")
        #expect(waitingStatus.value?.message == "Waiting for mac-desktop: 2nd in line, behind ci job \(otherJob)…")
        #expect(try finalStatus(environment, id).resource == "mac-desktop")
    }

    @Test func goesAfterAnAgentJobThatWasSubmittedBeforeIt() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let earlierJobRunner = try environment.addWaitingJob(
            otherJob, submittedAt: sessionTestStart.addingTimeInterval(-10), waitingFor: ["mac-desktop"])
        defer { earlierJobRunner.release() }
        let script = TickScript()
        let waitingStatus = ObservedStatus()
        let store = environment.store
        script.on(tick: 2) { waitingStatus.record(try? store.readStoredStatus(id)) }
        script.on(tick: 3) { try? store.requestEnd(id) }

        _ = environment.makeKeeper(onSleep: script.tick).run(id)

        #expect(waitingStatus.value?.message == "Waiting for mac-desktop: 2nd in line, behind agent job \(otherJob)…")
        #expect(try finalStatus(environment, id).resource == nil)
    }

    @Test func goesBeforeAnAgentJobThatWasSubmittedAfterIt() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let laterJobRunner = try environment.addWaitingJob(
            otherJob, submittedAt: sessionTestStart.addingTimeInterval(10), waitingFor: ["mac-desktop"])
        defer { laterJobRunner.release() }
        let store = environment.store
        let script = TickScript()
        script.on(tick: 1) { try? store.requestEnd(id) }

        _ = environment.makeKeeper(onSleep: script.tick).run(id)

        #expect(try finalStatus(environment, id).resource == "mac-desktop")
    }

    @Test func leavesTheLineWhenTheKeeperOfASessionAheadIsGone() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let crashedKeeper = try environment.addWaitingSession(
            "20261214-080000-aaaaaa", submittedAt: sessionTestStart.addingTimeInterval(-10), waitingFor: ["mac-desktop"])
        let store = environment.store
        let script = TickScript()
        script.on(tick: 2) { crashedKeeper.release() }
        script.on(tick: 4) { try? store.requestEnd(id) }

        _ = environment.makeKeeper(onSleep: script.tick).run(id)

        #expect(try finalStatus(environment, id).resource == "mac-desktop")
    }

    @Test func givesUpItsPlaceWhenNobodyPollsForTwoMinutes() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let held = try environment.holdResource(
            .macDesktop, as: LockHolder(jobID: otherJob, client: .ci, since: sessionTestStart))
        defer { held.release() }
        let script = TickScript()

        #expect(environment.makeKeeper(onSleep: script.tick).run(id) == 0)

        let status = try finalStatus(environment, id)
        #expect(status.state == .ended)
        #expect(status.endReason == .startFailed)
        #expect(status.message == "Nobody polled for 120 s while waiting for mac-desktop")
        #expect(script.ticks == 120)
        #expect(environment.tools.calls(of: "macui launch").isEmpty)
        #expect(LockAcquisition.isHeld(environment.locks.lock(for: .macDesktop)))
    }

    @Test func givesUpItsPlaceAfterSixtyMinutesEvenWhenItIsPolled() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let holder = LockHolder(jobID: otherJob, client: .ci, since: sessionTestStart)
        let held = try environment.holdResource(.macDesktop, as: holder)
        defer { held.release() }
        let script = TickScript()
        poll(id, on: Array(stride(from: 60, through: 3540, by: 60)), script: script, in: environment)

        _ = environment.makeKeeper(onSleep: script.tick).run(id)

        let status = try finalStatus(environment, id)
        #expect(status.endReason == .startFailed)
        #expect(status.message == "Gave up after 3600 s waiting for mac-desktop: held by \(holder.summary)")
        #expect(script.ticks == 3600)
    }

    @Test func endsAsRequestedByTheClientWhileWaitingWithoutTakingTheResource() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let held = try environment.holdResource(
            .macDesktop, as: LockHolder(jobID: otherJob, client: .ci, since: sessionTestStart))
        defer { held.release() }
        let store = environment.store
        let script = TickScript()
        script.on(tick: 3) { try? store.requestEnd(id) }

        #expect(environment.makeKeeper(onSleep: script.tick).run(id) == 0)

        let status = try finalStatus(environment, id)
        #expect(status.state == .ended)
        #expect(status.endReason == .endedByClient)
        #expect(status.message == "Ended by the client")
        #expect(status.resource == nil)
        #expect(status.waitingFor == nil)
        #expect(environment.tools.calls(of: "macui launch").isEmpty)
        #expect(LockAcquisition.isHeld(environment.locks.lock(for: .macDesktop)))
    }

    @Test func endsAsRequestedByTheClientOnSIGTERMWhileWaiting() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let held = try environment.holdResource(
            .macDesktop, as: LockHolder(jobID: otherJob, client: .ci, since: sessionTestStart))
        defer { held.release() }
        let clock = environment.clock

        _ = environment.makeKeeper(isTerminationRequested: { clock.now > sessionTestStart.addingTimeInterval(2) }).run(id)

        #expect(try finalStatus(environment, id).endReason == .endedByClient)
    }

    @Test func namesBothSimulatorSlotsWhileWaitingAndTakesTheFirstOneThatIsReleased() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .ios, device: "iphone")
        let firstHolder = LockHolder(jobID: otherJob, client: .ci, since: sessionTestStart)
        let first = try environment.holdResource(.simSlot1, as: firstHolder)
        let second = try environment.holdResource(
            .simSlot2, as: LockHolder(sessionID: "20261214-080000-aaaaaa", client: .agent, since: sessionTestStart))
        defer {
            first.release()
            second.release()
        }
        let store = environment.store
        let waitingStatus = ObservedStatus()
        let script = TickScript()
        script.on(tick: 1) { waitingStatus.record(try? store.readStoredStatus(id)) }
        script.on(tick: 3) { second.release() }
        script.on(tick: 6) { try? store.requestEnd(id) }

        _ = environment.makeKeeper(onSleep: script.tick).run(id)

        #expect(
            waitingStatus.value?.message
                == "Waiting for sim-slot-1 or sim-slot-2: 1st in line; held by \(firstHolder.summary)…")
        #expect(waitingStatus.value?.waitingFor == ["sim-slot-1", "sim-slot-2"])
        #expect(try finalStatus(environment, id).resource == "sim-slot-2")
    }

    @Test func endsAsStartFailedWhenMacUIRefusesToLaunch() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        environment.tools.fail("macui launch", exitStatus: 69, standardError: "Accessibility is not granted")

        _ = environment.makeKeeper().run(id)

        let status = try finalStatus(environment, id)
        #expect(status.endReason == .startFailed)
        #expect(status.message.contains("remove the old macui entry first"))
        #expect(status.message.contains("Accessibility is not granted"))
        #expect(environment.tools.calls(of: "macui terminate").isEmpty)
        #expect(!LockAcquisition.isHeld(environment.locks.lock(for: .macDesktop)))
        #expect(!environment.store.isKeeperAlive(id))
    }

    @Test func endsAsStartFailedWithoutLaunchingWhileASystemDialogIsOnScreen() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        environment.desktop.setSystemDialogs([makePrivacyDialog()])

        _ = environment.makeKeeper().run(id)

        let status = try finalStatus(environment, id)
        #expect(status.endReason == .startFailed)
        #expect(status.message.hasPrefix("A system dialog (UserNotificationCenter) is on builder's desktop at 100,200 400x300; someone at the Mac must answer it"))
        #expect(environment.tools.calls(of: "macui launch").isEmpty)
    }

    @Test func endsAsStartFailedWhenMacUILaunchTimesOut() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        environment.tools.timeOut("macui launch")

        _ = environment.makeKeeper().run(id)

        let status = try finalStatus(environment, id)
        #expect(status.endReason == .startFailed)
        #expect(status.message.contains("did not finish within 30 s"))
    }

    @Test func endsAsStartFailedWhenMacUIReportsAnotherApp() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        environment.tools.setLaunchedApp(pid: 99, bundleID: "com.apple.finder")

        _ = environment.makeKeeper().run(id)

        #expect(try finalStatus(environment, id).endReason == .startFailed)
    }

    @Test func stillEndsWhenTheAppAlreadyQuitAndMacUIRefusesToTerminateIt() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        environment.tools.fail("macui terminate", exitStatus: 77, standardError: "Process 4321 is not running")
        let store = environment.store
        let script = TickScript()
        script.on(tick: 2) { try? store.requestEnd(id) }

        #expect(environment.makeKeeper(onSleep: script.tick).run(id) == 0)

        let status = try finalStatus(environment, id)
        #expect(status.endReason == .endedByClient)
        let log = try String(contentsOf: store.files(for: id).log, encoding: .utf8)
        #expect(log.contains("Could not stop the app: Process 4321 is not running"))
    }

    @Test func stopsTheAppWithThePidAnActionStoredAfterTheKeeperLaunchedIt() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let store = environment.store
        let script = TickScript()
        script.on(tick: 1) {
            guard var status = try? store.readStoredStatus(id) else { return }
            status.app.pid = 5555
            try? store.writeStatus(status, for: id)
            try? store.requestEnd(id)
        }

        #expect(environment.makeKeeper(onSleep: script.tick).run(id) == 0)

        let terminateCall = try #require(environment.tools.calls(of: "macui terminate").first)
        #expect(Array(terminateCall.arguments.prefix(3)) == ["terminate", "--pid", "5555"])
        #expect(try finalStatus(environment, id).app.pid == 5555)
    }

    @Test func stopsAProcessLeftRunningInsideTheInternalFolderBeforeDeletingIt() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let store = environment.store
        let leftOver = store.files(for: id).appCopy(named: "Fixture.app").appending(path: "Contents/MacOS/Fixture")
        environment.desktop.setProcesses([
            RunningProcess(name: "Fixture", pid: 9001, executablePath: leftOver.path),
            RunningProcess(name: "Terminal", pid: 996, executablePath: "/System/Terminal"),
        ])
        let script = TickScript()
        script.on(tick: 1) { try? store.requestEnd(id) }

        #expect(environment.makeKeeper(onSleep: script.tick).run(id) == 0)

        #expect(environment.events.events.contains("quit 9001"))
        #expect(!environment.events.events.contains("quit 996"))
        let log = try String(contentsOf: store.files(for: id).log, encoding: .utf8)
        #expect(log.contains("Stopped Fixture (pid 9001)"))
    }

    @Test func stopsAppsLeftInAnyStageFolderBeforeLaunchingAMacSession() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let store = environment.store
        let leftBySession = environment.paths.sessionStageDirectory(id: "20261215-201541-468b8b")
            .appending(path: "app/Fixture.app/Contents/MacOS/Fixture")
        let leftByJob = environment.paths.stageRoot.appending(path: "workspace/Debug/Fixture.app/Contents/MacOS/Fixture")
        environment.desktop.setProcesses([
            RunningProcess(name: "Fixture", pid: 27198, executablePath: leftBySession.path),
            RunningProcess(name: "Fixture", pid: 22614, executablePath: leftByJob.path),
            RunningProcess(name: "Fixture", pid: 7, executablePath: "/Applications/Fixture.app/Contents/MacOS/Fixture"),
        ])
        let script = TickScript()
        script.on(tick: 1) { try? store.requestEnd(id) }

        #expect(environment.makeKeeper(onSleep: script.tick).run(id) == 0)

        let events = environment.events.events
        #expect(events.contains("quit 27198"))
        #expect(events.contains("quit 22614"))
        #expect(!events.contains("quit 7"))
    }

    @Test func proceedsWithTeardownWhenAnActionKeepsTheActionLock() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let store = environment.store
        let actionHolder = LockHolder(sessionID: id.rawValue, client: .agent, since: sessionTestStart)
        let actionLock = try #require(try LockAcquisition.tryAcquire(store.actionLock(for: id), holder: actionHolder))
        defer { actionLock.release() }
        let script = TickScript()
        script.on(tick: 1) { try? store.requestEnd(id) }

        #expect(environment.makeKeeper(onSleep: script.tick).run(id) == 0)

        #expect(try finalStatus(environment, id).state == .ended)
        #expect(environment.tools.calls(of: "macui terminate").count == 1)
        let log = try String(contentsOf: store.files(for: id).log, encoding: .utf8)
        #expect(log.contains("An action still runs"))
    }

    @Test func waitsForARunningActionBeforeStoppingTheApp() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        let store = environment.store
        let actionHolder = LockHolder(sessionID: id.rawValue, client: .agent, since: sessionTestStart)
        let actionLock = try #require(try LockAcquisition.tryAcquire(store.actionLock(for: id), holder: actionHolder))
        let script = TickScript()
        script.on(tick: 1) { try? store.requestEnd(id) }
        let keeper = environment.makeKeeper(actionLockWaitSeconds: 10, onSleep: script.tick)
        let releaser = Thread {
            Thread.sleep(forTimeInterval: 0.3)
            actionLock.release()
        }

        releaser.start()
        _ = keeper.run(id)

        let log = try String(contentsOf: store.files(for: id).log, encoding: .utf8)
        #expect(!log.contains("An action still runs"))
        #expect(try finalStatus(environment, id).state == .ended)
    }

    // MARK: iOS

    @Test func startsAnIOSSessionOnACopyAndChecksItInAtTheEnd() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .ios, device: "iphone")
        let files = environment.store.files(for: id)
        let store = environment.store
        let script = TickScript()
        script.on(tick: 2) { try? store.requestEnd(id) }
        let copiesWhileRunning = ObservationBox()
        let tools = environment.tools
        script.on(tick: 1) { copiesWhileRunning.recordCopyNames(tools.copyNames) }

        #expect(environment.makeKeeper(onSleep: script.tick).run(id) == 0)

        let status = try finalStatus(environment, id)
        #expect(status.endReason == .endedByClient)
        #expect(status.resource == "sim-slot-1")
        #expect(status.simulator?.model == "iPhone 17")
        #expect(status.simulator?.name == "mac-node copy sim-slot-1 session \(id)")
        #expect(copiesWhileRunning.copyNames == ["mac-node copy sim-slot-1 session \(id)"])
        #expect(environment.tools.copyNames.isEmpty)

        let udid = try #require(status.simulator?.udid)
        let subcommands = environment.tools.simctlCalls.map { $0[0] }
        let bootIndex = try #require(subcommands.firstIndex(of: "bootstatus"))
        let installIndex = try #require(subcommands.firstIndex(of: "install"))
        let launchIndex = try #require(subcommands.firstIndex(of: "launch"))
        #expect(bootIndex < installIndex && installIndex < launchIndex)
        #expect(environment.tools.simctlCalls.contains(["install", udid, sessionTestApp.path]))
        let launch = try #require(environment.tools.calls(of: "simctl launch").first)
        #expect(launch.arguments == [
            "simctl", "launch", "--terminate-running-process", "--stdout=\(files.appOutputLog.path)",
            "--stderr=\(files.appOutputLog.path)", udid, "dev.macnode.fixture",
        ])
        #expect(launch.environment == ["SIMCTL_CHILD_OS_ACTIVITY_DT_MODE": "YES"])
        #expect(environment.tools.simctlCalls.last == ["delete", udid])
    }

    @Test func checksTheAXeVersionBeforeTakingAnythingForAnIOSSession() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .ios)

        _ = environment.makeKeeper().run(id)

        let calls = environment.tools.calls
        #expect(calls.first?.executable == "/opt/test-bin/AXe/axe")
        #expect(calls.first?.arguments == ["--version"])
        #expect(calls.first?.timeoutSeconds == 20)
    }

    @Test func refusesAnIOSSessionWhenAXeIsNotThePinnedVersion() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .ios)
        environment.tools.setAXeVersionOutput("2.1.9")

        _ = environment.makeKeeper().run(id)

        let status = try finalStatus(environment, id)
        #expect(status.endReason == .startFailed)
        #expect(status.message.contains("expected version \(AXePin.version)"))
        #expect(environment.tools.simctlCalls.isEmpty)
        #expect(!LockAcquisition.isHeld(environment.locks.lock(for: .simSlot1)))
    }

    @Test func checksMacUIGrantsBeforeTakingTheDesktopOrLaunching() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)

        _ = environment.makeKeeper().run(id)

        #expect(environment.tools.calls.first?.arguments == ["permissions"])
        #expect(environment.tools.calls(of: "macui permissions").count == 1)
    }

    @Test(arguments: [
        (false, false, "macui lacks Accessibility and Screen Recording; "),
        (false, true, "macui lacks Accessibility; "),
        (true, false, "macui lacks Screen Recording; "),
    ])
    func refusesAMacSessionWithoutTheGrantsAndNamesTheOwnerStep(accessibility: Bool, screenRecording: Bool, expectedStart: String) throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac)
        environment.tools.setMacUIGrants(accessibility: accessibility, screenRecording: screenRecording)

        _ = environment.makeKeeper().run(id)

        let status = try finalStatus(environment, id)
        #expect(status.endReason == .startFailed)
        #expect(status.message.contains(expectedStart + "After every install of mac-node"))
        #expect(status.message.contains("then add /opt/test-bin/macui again"))
        #expect(environment.tools.calls(of: "macui launch").isEmpty)
        #expect(!LockAcquisition.isHeld(environment.locks.lock(for: .macDesktop)))
    }

    @Test func usesTheSecondSlotWhenTheFirstIsBusy() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .ios)
        let held = try environment.holdResource(
            .simSlot1, as: LockHolder(jobID: otherJob, client: .ci, since: sessionTestStart))
        defer { held.release() }
        let store = environment.store
        let script = TickScript()
        script.on(tick: 1) { try? store.requestEnd(id) }

        _ = environment.makeKeeper(onSleep: script.tick).run(id)

        let status = try finalStatus(environment, id)
        #expect(status.resource == "sim-slot-2")
        #expect(status.simulator?.name == "mac-node copy sim-slot-2 session \(id)")
    }

    @Test func checksTheCopyInEvenWhenInstallingTheAppFails() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .ios)
        environment.tools.fail("simctl install", exitStatus: 1, standardError: "bundle is invalid")

        _ = environment.makeKeeper().run(id)

        let status = try finalStatus(environment, id)
        #expect(status.endReason == .startFailed)
        #expect(status.message.contains("bundle is invalid"))
        #expect(environment.tools.copyNames.isEmpty)
        #expect(!LockAcquisition.isHeld(environment.locks.lock(for: .simSlot1)))
    }
}

private final class ObservationBox: @unchecked Sendable {
    struct Snapshot {
        let isKeeperAlive: Bool
        let resourceHolder: LockHolder?
        let sessionHolder: LockHolder?
        let state: SessionStatus?
    }

    private let stateLock = NSLock()
    private var snapshot: Snapshot?
    private var recordedCopyNames: [String]?

    var value: Snapshot? { stateLock.withLock { snapshot } }
    var copyNames: [String]? { stateLock.withLock { recordedCopyNames } }

    func record(isKeeperAlive: Bool, resourceHolder: LockHolder?, sessionHolder: LockHolder?, state: SessionStatus?) {
        stateLock.withLock {
            snapshot = Snapshot(
                isKeeperAlive: isKeeperAlive, resourceHolder: resourceHolder, sessionHolder: sessionHolder, state: state)
        }
    }

    func recordCopyNames(_ names: [String]) {
        stateLock.withLock { recordedCopyNames = names }
    }
}
