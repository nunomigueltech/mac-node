import Foundation
import Testing

@testable import MacRunCore

private let file = URL(filePath: "/Volumes/Build/mac-test/jobs/1/status.json")

/// Opens `file` with an `open` that throws `error` the first `failureCount` times.
private func open(failing failureCount: Int, with error: any Error) -> (result: Result<Int, any Error>, attempts: Int, pauses: [TimeInterval], reports: [String]) {
    var attempts = 0
    var pauses: [TimeInterval] = []
    var reports: [String] = []
    let result = Result {
        try RefusedFileAccess.retrying(file, pause: { pauses.append($0) }, report: { reports.append($0) }) {
            attempts += 1
            if attempts <= failureCount { throw error }
            return attempts
        }
    }
    return (result, attempts, pauses, reports)
}

private func posixError(_ code: Int32) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code))
}

@Suite struct RefusedFileAccessTests {
    @Test(arguments: [EPERM, EACCES])
    func triesAgainAfterARefusalAndReportsIt(code: Int32) throws {
        let outcome = open(failing: 2, with: posixError(code))

        #expect(try outcome.result.get() == 3)
        #expect(outcome.pauses == [0.1, 0.4])
        #expect(outcome.reports == [
            "macOS refused to open /Volumes/Build/mac-test/jobs/1/status.json (errno \(code)); attempt 3 opened it"
        ])
    }

    @Test func recognisesTheRefusalInsideAFoundationError() throws {
        let error = NSError(
            domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError,
            userInfo: [NSUnderlyingErrorKey: posixError(EPERM)])

        #expect(try open(failing: 1, with: error).result.get() == 2)
    }

    @Test func givesUpOnALastingRefusalAndNamesTheFileAndCode() {
        let outcome = open(failing: .max, with: posixError(EPERM))

        #expect(outcome.attempts == 5)
        #expect(throws: RefusedFileAccess.LastingRefusal.self) { try outcome.result.get() }
        #expect(
            outcome.result.failureDescription
                == "macOS refused to open /Volumes/Build/mac-test/jobs/1/status.json 5 times: errno 1, "
                + "Operation not permitted")
    }

    @Test func throwsAnyOtherErrorAtOnce() {
        let outcome = open(failing: .max, with: posixError(ENOENT))

        #expect(outcome.attempts == 1)
        #expect(outcome.pauses.isEmpty)
    }

    @Test func readsAFileThatIsNotThereAsNil() throws {
        let missing = try makeTemporaryDirectory().appending(path: "result.json")

        #expect(try ContractJSON.readIfPresent(JobResult.self, from: missing) == nil)
    }

    @Test func failsForAFileThatStaysUnreadable() throws {
        let unreadable = try makeTemporaryDirectory().appending(path: "result.json")
        try Data("{}".utf8).write(to: unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)

        #expect(throws: RefusedFileAccess.LastingRefusal.self) {
            try ContractJSON.readIfPresent(JobResult.self, from: unreadable)
        }
    }
}

extension Result {
    fileprivate var failureDescription: String? {
        if case .failure(let error) = self { return describeForUser(error) }
        return nil
    }
}
