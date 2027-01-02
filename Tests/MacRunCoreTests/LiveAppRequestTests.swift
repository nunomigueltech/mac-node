import Foundation
import LiveCopyCore
import Testing
import UICore
import XCDriverCore

@testable import MacRunCore

/// A live session whose keeper runs here: each request is written as the keeper sleeps, and answered at its next
/// pass. After the last one the session is ended.
final class RequestingClient: @unchecked Sendable {
    let environment: SessionTestEnvironment
    let id: SessionID
    private let changes: [LiveAppChange]
    private var sent: [LiveAppRequest] = []
    private(set) var results: [LiveAppResult] = []
    /// The stored pid at the time of each result.
    private(set) var processIDs: [Int32?] = []

    init(_ changes: [LiveAppChange], fixture: String? = nil, isKeyboardNavigationOn: Bool? = nil) throws {
        environment = try SessionTestEnvironment()
        var app = sessionTestApp
        app.bundleID = LiveCopy.supportedBundleID
        id = try environment.createSession(
            target: .live, app: app, fixture: fixture, isKeyboardNavigationOn: isKeyboardNavigationOn)
        self.changes = changes
    }

    var copies: FakeLiveCopies { environment.liveCopies }

    func runKeeper() {
        _ = environment.makeKeeper(onSleep: { [self] in sendNext() }).run(id)
    }

    private func sendNext() {
        if let last = sent.last {
            guard let result = try? ContractJSON.read(LiveAppResult.self, from: files.liveAppResult), result.id == last.id
            else { return }
            results.append(result)
            processIDs.append(try? environment.store.readStoredStatus(id).app.pid)
        }
        guard sent.count < changes.count else { return try! environment.store.requestEnd(id) }
        let request = LiveAppRequest(change: changes[sent.count], expiresAt: environment.clock.now.addingTimeInterval(10))
        sent.append(request)
        try! ContractJSON.write(request, to: files.liveAppRequest)
    }

    private var files: SessionFiles { environment.store.files(for: id) }
}

struct LiveAppRequestTests {
    @Test func keepsTheSessionWithoutAnAppAfterTerminateAndStartsItAgainOnLaunch() throws {
        let client = try RequestingClient([.terminate, .launch(arguments: ["--appearance=dark"])])

        client.runKeeper()

        #expect(client.processIDs == [nil, 4243])
        #expect(client.copies.startedCopies.first?.isQuit == true)
        #expect(client.copies.launches.last?.arguments.last == "--appearance=dark")
        #expect(try client.environment.store.readStoredStatus(client.id).endReason == .endedByClient)
        #expect(client.copies.startedCopies.last?.isStopped == true)
    }

    @Test(arguments: [true, false])
    func recordsThePassAndKeepsTheNoteOnlyForACopyThatStarted(_ starts: Bool) throws {
        let client = try RequestingClient([])
        client.copies.proofOutcome = ProofOutcome(note: "macOS changed")
        client.copies.launchFailure = { _ in starts ? nil : "The hidden copy opened no window" }

        client.runKeeper()

        #expect(client.copies.recordedPasses == (starts ? 1 : 0))
        #expect(try client.environment.store.readStoredStatus(client.id).note == "macOS changed")
    }

    @Test func emptiesTheCopysPreferencesAtTheSessionsFirstStartOnly() throws {
        let client = try RequestingClient([.launch(arguments: [])])

        client.runKeeper()

        #expect(client.copies.launches.map(\.emptiesPreferences) == [true, false])
    }

    @Test func givesEachStartAfterItTheSystemLookThatTheSessionSet() throws {
        let client = try RequestingClient([.launch(arguments: []), .terminate, .launch(arguments: [])])
        let files = client.environment.store.files(for: client.id)
        client.copies.onLaunch = { number in
            if number == 1 { try! files.writeSystemAppearance(.dark) }
        }

        client.runKeeper()

        #expect(client.copies.launches.map(\.systemAppearance) == [nil, .dark, .dark])
    }

    @Test func saysTheDataIsKeptAndLeavesTheFixtureOutWhenTheBuildKeepsItsStore() throws {
        let client = try RequestingClient([.launch(arguments: [])], fixture: "plan")
        let kept = "/copy/tmp/\(client.id.rawValue)/carrel.sqlite"
        client.copies.openDatabases = { _, _ in [kept] }

        client.runKeeper()

        #expect(client.results.first?.data == .kept)
        let launches = client.copies.launches.map(\.arguments)
        #expect(launches.allSatisfy { $0.contains("--kept-store=\(client.id.rawValue)") })
        #expect(launches.first?.contains("--fixture=plan") == true)
        #expect(launches.last?.contains("--clean-store") == true)
        #expect(launches.last?.contains("--fixture=plan") == false)
    }

    @Test func saysTheDataIsNewAndPassesTheFixtureAgainWhenTheBuildDoesNot() throws {
        let client = try RequestingClient([.launch(arguments: [])], fixture: "plan")

        client.runKeeper()

        #expect(client.results.first?.data == .new)
        #expect(client.results.first?.note == LiveAppResult.newDataNote)
        #expect(client.copies.launches.last?.arguments.contains("--fixture=plan") == true)
    }

    @Test(arguments: ["exit 91", "exit 92", "exit 96", "exit 97", "signal 9"])
    func saysThatTheAppDidNotQuitCleanly(_ exit: String) throws {
        let client = try RequestingClient([.terminate])
        let copies = client.copies
        copies.onQuit = { copies.startedCopies.first?.exit = exit }

        client.runKeeper()

        #expect(client.results.first?.note == LiveAppResult.uncleanQuitNote(exit))
        #expect(client.processIDs == [nil])
    }

    @Test func addsNoNoteForACleanQuit() throws {
        let client = try RequestingClient([.terminate])
        let copies = client.copies
        copies.onQuit = { copies.startedCopies.first?.exit = "exit 0" }

        client.runKeeper()

        #expect(client.results.first?.note == nil)
    }

    @Test func staysActiveWithoutAnAppWhenTheStartFailsAndStartsAtTheNextCall() throws {
        let client = try RequestingClient([.launch(arguments: ["--broken"]), .launch(arguments: [])])
        client.copies.launchFailure = { $0 == 2 ? "The hidden copy opened no window" : nil }

        client.runKeeper()

        #expect(client.results.first?.error?.contains("The hidden copy opened no window") == true)
        #expect(client.results.first?.error?.contains("app_launch") == true)
        #expect(client.results.last?.error == nil)
        #expect(client.processIDs == [nil, 4244])
        #expect(try client.environment.store.readStoredStatus(client.id).endReason == .endedByClient)
    }

    @Test func killsACopyThatIsSlowToQuitAndStartsNoOtherOnceTheEndIsAskedFor() throws {
        let client = try RequestingClient([.launch(arguments: [])])
        let store = client.environment.store
        let id = client.id
        client.copies.onQuit = { try! store.requestEnd(id) }

        client.runKeeper()

        #expect(client.copies.startedCopies.first?.wasQuitAbandoned == true)
        #expect(client.copies.launches.count == 1)
        let result = try ContractJSON.read(LiveAppResult.self, from: store.files(for: id).liveAppResult)
        #expect(result.error == LiveAppResult.sessionEndingError)
    }

    @Test func givesUpAStartDuringWhichTheEndIsAskedFor() throws {
        let client = try RequestingClient([.launch(arguments: [])])
        let store = client.environment.store
        let id = client.id
        client.copies.onLaunch = { if $0 == 2 { try! store.requestEnd(id) } }

        client.runKeeper()

        #expect(client.copies.startedCopies.count == 1)
        let result = try ContractJSON.read(LiveAppResult.self, from: store.files(for: id).liveAppResult)
        #expect(result.error == LiveAppResult.sessionEndingError)
        #expect(try store.readStoredStatus(id).endReason == .endedByClient)
    }

    @Test func leavesAnExpiredRequestAlone() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .live)
        let file = environment.store.files(for: id).liveAppRequest
        let request = LiveAppRequest(change: .launch(arguments: []), expiresAt: sessionTestStart.addingTimeInterval(-1))
        try ContractJSON.write(request, to: file)

        _ = environment.makeKeeper().run(id)

        #expect(environment.liveCopies.launches.count == 1)
        #expect(!FileManager.default.fileExists(atPath: environment.store.files(for: id).liveAppResult.path))
    }

    // MARK: The calling side

    private func makeActiveSession() throws -> (environment: SessionTestEnvironment, id: SessionID) {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .live)
        var status = try environment.store.readStoredStatus(id)
        status.state = .active
        try environment.store.writeStatus(status, for: id)
        return (environment, id)
    }

    @Test func stopsWaitingWhenTheKeeperIsGone() throws {
        let (environment, id) = try makeActiveSession()

        #expect(throws: CommandLineError.self) {
            try environment.store.askKeeper(to: .terminate, of: id, now: sessionTestStart)
        }
    }

    @Test func aCallThatHoldsTheActionLockIsToldThatTheSessionEndsByItself() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .live)
        let store = environment.store
        let isToldToEnd = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            while (try? store.readStoredStatus(id).state) != .active { Thread.sleep(forTimeInterval: 0.01) }
            let lock = try! LockAcquisition.tryAcquire(store.actionLock(for: id), holder: nil)!
            defer { lock.release() }
            #expect(throws: CommandLineError.self) {
                try store.askKeeper(to: .terminate, of: id, now: sessionTestStart)
            }
            isToldToEnd.signal()
        }
        let copies = environment.liveCopies

        // The copy ends by itself once the call waits, so nobody asked for the end.
        _ = environment.makeKeeper(
            actionLockWaitSeconds: 20,
            onSleep: {
                while store.readLiveAppRequest(of: id) == nil { Thread.sleep(forTimeInterval: 0.01) }
                copies.startedCopies.first?.exit = "exit 0"
            }
        ).run(id)

        // Before the lock was given up: the keeper took it only after the call let go.
        #expect(isToldToEnd.wait(timeout: .now()) == .success)
        #expect(try store.readStoredStatus(id).endReason == .appExited)
    }

    @Test func takesOnlyTheResultWithItsOwnRequestsID() throws {
        let (environment, id) = try makeActiveSession()
        let store = environment.store
        let keeper = try #require(try LockAcquisition.tryAcquire(store.sessionLock(for: id), holder: nil))
        defer { keeper.release() }
        try store.writeLiveAppResult(LiveAppResult(id: "an-earlier-request", note: "old"), of: id)
        DispatchQueue.global().async {
            while store.readLiveAppRequest(of: id) == nil { Thread.sleep(forTimeInterval: 0.01) }
            let request = store.readLiveAppRequest(of: id)!
            try! store.writeLiveAppResult(LiveAppResult(id: request.id, note: "own"), of: id)
        }

        let result = try store.askKeeper(to: .terminate, of: id, now: sessionTestStart)

        #expect(result.note == "own")
    }
}
