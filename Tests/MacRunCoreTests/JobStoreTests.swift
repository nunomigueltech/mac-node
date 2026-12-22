import Foundation
import Testing

@testable import MacRunCore

private let submittedAt = Date(timeIntervalSince1970: 1_700_000_000)

private func makeStore() throws -> (store: JobStore, root: URL) {
    let root = try makeTemporaryDirectory()
    return (JobStore(paths: makeTestPaths(root: root)), root)
}

private func makeRequest() -> JobRequest {
    JobRequest(
        workspaceID: "0123456789abcdef",
        action: .test,
        platform: .iosSimulator,
        kind: .unit,
        subdir: "App",
        workspaceFile: nil,
        project: "App.xcodeproj",
        scheme: "App",
        device: nil,
        only: ["AppTests/Foo"],
        includePerformance: false,
        client: .agent,
        lockWaitSeconds: 600,
        submittedAt: submittedAt
    )
}

private func makeJob(in store: JobStore) throws -> JobID {
    try store.create(makeRequest(), now: submittedAt)
}

private func jsonObject(at file: URL) throws -> [String: Any] {
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
    return try #require(object as? [String: Any])
}

@Suite struct JobIDTests {
    @Test func generatedIDMatchesPatternAndEncodesUTCTime() throws {
        let id = JobID.generate(now: submittedAt)

        #expect(JobID(validating: id.rawValue) == id)
        #expect(id.rawValue.hasPrefix("20231114-221320-"))
    }

    @Test func generatedIDsDiffer() {
        #expect(JobID.generate(now: submittedAt) != JobID.generate(now: submittedAt))
    }

    @Test(arguments: [
        "../x", "20231114-221320-ABCDEF", "20231114-221320-abcde", "20231114-221320-abcdef0",
        "2023114-221320-abcdef", "20231114-22132-abcdef", "20231114-221320-abcdeg", "", "20231114221320abcdef",
    ])
    func validatingRejectsMalformedStrings(rawValue: String) {
        #expect(JobID(validating: rawValue) == nil)
    }

    @Test func encodesAsPlainStringAndRejectsInvalidStringWhenDecoding() throws {
        let id = try #require(JobID(validating: "20231114-221320-abcdef"))

        let encoded = try JSONEncoder().encode([id])
        #expect(String(decoding: encoded, as: UTF8.self) == "[\"20231114-221320-abcdef\"]")
        #expect(try JSONDecoder().decode([JobID].self, from: encoded) == [id])
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([JobID].self, from: Data("[\"../x\"]".utf8))
        }
    }
}

@Suite struct JobStoreTests {
    @Test func createWritesRequestStatusAndEmptyLog() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let id = try makeJob(in: store)

        #expect(try store.readRequest(id) == makeRequest())
        let status = try store.readStatus(id, now: submittedAt)
        #expect(status == JobStatus(state: .queued, message: "Queued", updatedAt: submittedAt))
        #expect(try Data(contentsOf: store.files(for: id).log).isEmpty)
        #expect(store.exists(id))
    }

    @Test func testTimeoutSurvivesTheRequestRoundTrip() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        var request = makeRequest()
        request.testTimeoutSeconds = 90
        let id = try store.create(request, now: submittedAt)

        #expect(try store.readRequest(id).testTimeoutSeconds == 90)
        #expect(try jsonObject(at: store.files(for: id).request)["test_timeout_seconds"] as? Int == 90)
    }

    @Test func cleanIsWrittenOnlyWhenSetAndReadsAsNotCleanWhenMissing() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        var request = makeRequest()
        let plainID = try store.create(request, now: submittedAt)
        request.clean = true
        let cleanID = try store.create(request, now: submittedAt)

        #expect(try jsonObject(at: store.files(for: plainID).request)["clean"] == nil)
        #expect(try store.readRequest(plainID).clean == nil)
        #expect(try jsonObject(at: store.files(for: cleanID).request)["clean"] as? Bool == true)
        #expect(try store.readRequest(cleanID).clean == true)
    }

    @Test func requestAndStatusJSONUseSnakeCaseKeys() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try makeJob(in: store)

        let request = try jsonObject(at: store.files(for: id).request)
        #expect(
            Set(request.keys) == [
                "workspace_id", "action", "platform", "kind", "subdir", "project", "scheme", "only",
                "include_performance", "client", "lock_wait_seconds", "submitted_at",
            ])
        #expect(request["platform"] as? String == "ios-sim")
        #expect(request["submitted_at"] as? String == "2023-11-14T22:13:20Z")

        let status = try jsonObject(at: store.files(for: id).status)
        #expect(Set(status.keys) == ["state", "message", "updated_at"])
    }

    @Test func waitingForIsEncodedOnlyWhenSet() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try makeJob(in: store)
        let waiting = JobStatus(
            state: .waitingForLock, message: "Waiting", updatedAt: submittedAt, waitingFor: ["sim-slot-1", "sim-slot-2"])

        try store.writeStatus(waiting, for: id)
        #expect(try jsonObject(at: store.files(for: id).status)["waiting_for"] as? [String] == ["sim-slot-1", "sim-slot-2"])

        try store.writeStatus(JobStatus(state: .building, message: "Building", updatedAt: submittedAt), for: id)
        #expect(try jsonObject(at: store.files(for: id).status)["waiting_for"] == nil)
    }

    @Test func readingUnknownJobThrowsNotFound() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let unknownID = JobID.generate(now: submittedAt)

        #expect(throws: JobStoreError.self) { try store.readRequest(unknownID) }
        #expect(throws: JobStoreError.self) { try store.readStatus(unknownID, now: submittedAt) }
        #expect(!store.exists(unknownID))
    }

    @Test func terminalStatusIsReportedAsStoredWithoutRunner() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try makeJob(in: store)
        let finished = JobStatus(
            state: .finished, message: "Done", updatedAt: submittedAt, outcome: .passed, exitCode: 0)
        try store.writeStatus(finished, for: id)

        #expect(try store.readStatus(id, now: submittedAt.addingTimeInterval(3600)) == finished)
    }

    @Test func runningStatusWithRunnerLockHeldIsReportedAsStored() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try makeJob(in: store)
        let building = JobStatus(state: .building, message: "Building", updatedAt: submittedAt)
        try store.writeStatus(building, for: id)
        let heldLock = try LockAcquisition.tryAcquire(store.runnerLock(for: id), holder: nil)
        defer { heldLock?.release() }

        #expect(heldLock != nil)
        #expect(try store.readStatus(id, now: submittedAt.addingTimeInterval(3600)) == building)
    }

    @Test func runningStatusWithoutRunnerIsReportedAsFailed() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try makeJob(in: store)
        try store.writeStatus(JobStatus(state: .building, message: "Building", updatedAt: submittedAt), for: id)
        let now = submittedAt.addingTimeInterval(1)

        let status = try store.readStatus(id, now: now)

        #expect(
            status
                == JobStatus(
                    state: .failed,
                    message: "Runner exited without finishing",
                    updatedAt: now,
                    outcome: .error,
                    exitCode: 70
                ))
    }

    @Test func queuedStatusWithinGraceIsReportedAsQueued() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try makeJob(in: store)
        let now = submittedAt.addingTimeInterval(JobStore.runnerStartGraceSeconds - 1)

        #expect(try store.readStatus(id, now: now).state == .queued)
    }

    @Test func queuedStatusPastGraceIsReportedAsFailed() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try makeJob(in: store)
        let now = submittedAt.addingTimeInterval(JobStore.runnerStartGraceSeconds + 1)

        #expect(try store.readStatus(id, now: now).state == .failed)
    }

    @Test func readStatusNeverWritesTheStatusFile() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try makeJob(in: store)
        let before = try Data(contentsOf: store.files(for: id).status)

        _ = try store.readStatus(id, now: submittedAt.addingTimeInterval(3600))

        #expect(try Data(contentsOf: store.files(for: id).status) == before)
    }

    @Test func cancelRequestCreatesMarker() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try makeJob(in: store)
        #expect(!store.isCancelRequested(id))

        try store.requestCancel(id)

        #expect(store.isCancelRequested(id))
    }

    @Test func resultIsNilUntilWrittenThenRoundTrips() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try makeJob(in: store)
        #expect(try store.readResult(id) == nil)
        let result = JobResult(
            outcome: .buildFailed, exitCode: 2, resultsDirectory: "/results/x", finishedAt: submittedAt)

        try store.writeResult(result, for: id)

        #expect(try store.readResult(id) == result)
        let json = try jsonObject(at: store.files(for: id).result)
        #expect(Set(json.keys) == ["outcome", "exit_code", "results_directory", "finished_at"])
        #expect(json["outcome"] as? String == "build_failed")
    }

    @Test func listJobIDsIgnoresJunkAndSortsAscending() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let later = try store.create(makeRequest(), now: submittedAt.addingTimeInterval(60))
        let earlier = try store.create(makeRequest(), now: submittedAt)
        let jobsDirectory = makeTestPaths(root: root).jobsDirectory
        try FileManager.default.createDirectory(
            at: jobsDirectory.appending(path: "not-a-job"), withIntermediateDirectories: true)
        try Data().write(to: jobsDirectory.appending(path: ".DS_Store"))

        #expect(try store.listJobIDs() == [earlier, later])
    }

    @Test func listJobIDsIsEmptyBeforeAnyJobExists() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(try store.listJobIDs().isEmpty)
    }

    @Test func runnerLockIsNamedAfterJobAndLivesInJobDirectory() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try makeJob(in: store)

        let lock = store.runnerLock(for: id)

        #expect(lock.name == "runner \(id)")
        #expect(lock.fileURL == store.files(for: id).runnerLock)
    }
}

@Suite struct JobLogTests {
    private func makeJobWithLog(_ contents: Data) throws -> (store: JobStore, id: JobID, root: URL) {
        let (store, root) = try makeStore()
        let id = try makeJob(in: store)
        try contents.write(to: store.files(for: id).log)
        return (store, id, root)
    }

    @Test func appendLogAddsLinesWithNewline() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try makeJob(in: store)

        try store.appendLog("one", to: id)
        try store.appendLog("two", to: id)

        #expect(try store.readLog(id, fromOffset: 0, maxBytes: 100).text == "one\ntwo\n")
    }

    @Test func readsFromStart() throws {
        let (store, id, root) = try makeJobWithLog(Data("alpha\nbeta\n".utf8))
        defer { try? FileManager.default.removeItem(at: root) }

        let chunk = try store.readLog(id, fromOffset: 0, maxBytes: 100)

        #expect(chunk == LogChunk(text: "alpha\nbeta\n", nextOffset: 11, isTruncated: false))
    }

    @Test func readsFromMiddleOffset() throws {
        let (store, id, root) = try makeJobWithLog(Data("alpha\nbeta\n".utf8))
        defer { try? FileManager.default.removeItem(at: root) }

        let chunk = try store.readLog(id, fromOffset: 6, maxBytes: 100)

        #expect(chunk == LogChunk(text: "beta\n", nextOffset: 11, isTruncated: false))
    }

    @Test func offsetPastEndGivesEmptyTextAndLogSize() throws {
        let (store, id, root) = try makeJobWithLog(Data("alpha\n".utf8))
        defer { try? FileManager.default.removeItem(at: root) }

        let chunk = try store.readLog(id, fromOffset: 500, maxBytes: 100)

        #expect(chunk == LogChunk(text: "", nextOffset: 6, isTruncated: false))
    }

    @Test func truncationKeepsLastBytesOnLineBoundary() throws {
        let (store, id, root) = try makeJobWithLog(Data("first line\nsecond line\nthird line\n".utf8))
        defer { try? FileManager.default.removeItem(at: root) }

        // The last 20 bytes start mid-line ("ine\nthird line\n"); only the whole last line remains.
        let chunk = try store.readLog(id, fromOffset: 0, maxBytes: 20)

        #expect(chunk == LogChunk(text: "third line\n", nextOffset: 34, isTruncated: true))
    }

    @Test func truncationWithoutNewlineKeepsRawTail() throws {
        let (store, id, root) = try makeJobWithLog(Data("abcdefghij".utf8))
        defer { try? FileManager.default.removeItem(at: root) }

        let chunk = try store.readLog(id, fromOffset: 0, maxBytes: 4)

        #expect(chunk == LogChunk(text: "ghij", nextOffset: 10, isTruncated: true))
    }

    @Test func invalidUTF8IsReplacedInsteadOfThrowing() throws {
        let (store, id, root) = try makeJobWithLog(Data([0x61, 0xFF, 0xFE, 0x62, 0x0A]))
        defer { try? FileManager.default.removeItem(at: root) }

        let chunk = try store.readLog(id, fromOffset: 0, maxBytes: 100)

        #expect(chunk.text.contains("a"))
        #expect(chunk.text.contains("\u{FFFD}"))
        #expect(chunk.nextOffset == 5)
    }
}
