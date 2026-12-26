import Foundation
import LiveCopyCore
import Testing
import UICore
import XCDriverCore

@testable import MacRunCore

/// A live session whose keeper runs here: each request is written as the keeper sleeps, and answered at its next
/// pass. After the last one the session is ended.
private final class RequestingClient: @unchecked Sendable {
    let environment: SessionTestEnvironment
    let id: SessionID
    private let changes: [LiveAppChange]
    private var sent: [LiveAppRequest] = []
    private(set) var results: [LiveAppResult] = []
    /// The stored pid at the time of each result.
    private(set) var processIDs: [Int32?] = []

    init(_ changes: [LiveAppChange], fixture: String? = nil) throws {
        environment = try SessionTestEnvironment()
        var app = sessionTestApp
        app.bundleID = LiveCopy.supportedBundleID
        id = try environment.createSession(target: .live, app: app, fixture: fixture)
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

    @Test func emptiesTheCopysPreferencesAtTheSessionsFirstStartOnly() throws {
        let client = try RequestingClient([.launch(arguments: [])])

        client.runKeeper()

        #expect(client.copies.launches.map(\.emptiesPreferences) == [true, false])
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
        #expect(client.copies.launches.last?.arguments.contains("--fixture=plan") == true)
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

    @Test func endsAfterAStartDuringWhichTheEndWasAskedFor() throws {
        let client = try RequestingClient([.launch(arguments: [])])
        let store = client.environment.store
        let id = client.id
        client.copies.onLaunch = { if $0 == 2 { try! store.requestEnd(id) } }

        client.runKeeper()

        #expect(try store.readStoredStatus(id).endReason == .endedByClient)
        #expect(client.copies.launches.count == 2)
        #expect(client.copies.startedCopies.allSatisfy { $0.isStopped || $0.isQuit })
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

    @Test func tellsAWaitingCallThatTheSessionEndsBeforeItWaitsForThatCallsLock() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .live)
        let store = environment.store
        let file = store.files(for: id).liveAppRequest
        let request = LiveAppRequest(change: .terminate, expiresAt: sessionTestStart.addingTimeInterval(60))
        let caller = try #require(try LockAcquisition.tryAcquire(store.actionLock(for: id), holder: nil))
        defer { caller.release() }

        _ = environment.makeKeeper(onSleep: {
            try! ContractJSON.write(request, to: file)
            try! store.requestEnd(id)
        }).run(id)

        let result = try ContractJSON.read(LiveAppResult.self, from: store.files(for: id).liveAppResult)
        #expect(result == LiveAppResult(id: request.id, error: LiveAppResult.sessionEndingError))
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
