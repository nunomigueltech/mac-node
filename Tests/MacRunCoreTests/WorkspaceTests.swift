import Foundation
import Testing

@testable import MacRunCore

private func makeStore() throws -> (store: WorkspaceStore, root: URL) {
    let root = try makeTemporaryDirectory()
    return (WorkspaceStore(paths: makeTestPaths(root: root)), root)
}

private let firstMoment = Date(timeIntervalSince1970: 1_700_000_000)
private let secondMoment = Date(timeIntervalSince1970: 1_700_000_500)

private func makeLastResult(finishedAt: Date) -> LastJobResult {
    LastJobResult(
        jobID: "20231114-221320-abcdef",
        action: .test,
        platform: .iosSimulator,
        kind: .unit,
        outcome: .testsFailed,
        finishedAt: finishedAt
    )
}

@Suite struct WorkspaceIDTests {
    @Test func sameSourcePathGivesSameID() {
        #expect(WorkspaceID.forSourcePath("/src/app") == WorkspaceID.forSourcePath("/src/app"))
    }

    @Test func idIsSixteenLowercaseHexCharacters() {
        let id = WorkspaceID.forSourcePath("/src/app")
        #expect(WorkspaceID(validating: id.rawValue) == id)
    }

    @Test func idMatchesKnownSHA256Prefix() {
        // sha256("abc") starts with ba7816bf8f01cfea
        #expect(WorkspaceID.forSourcePath("abc").rawValue == "ba7816bf8f01cfea")
    }

    @Test func differentSourcePathsGiveDifferentIDs() {
        #expect(WorkspaceID.forSourcePath("/src/a") != WorkspaceID.forSourcePath("/src/b"))
    }

    @Test(arguments: ["", "abc", "ABCDEF0123456789", "0123456789abcdeg", "0123456789abcdef0", "../0123456789ab"])
    func validatingRejectsMalformedStrings(rawValue: String) {
        #expect(WorkspaceID(validating: rawValue) == nil)
    }
}

@Suite struct WorkspaceStoreTests {
    @Test func initializeCreatesDirectoriesAndMeta() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let id = try store.initialize(sourcePath: "/src/app", branch: "main", now: firstMoment)

        let layout = store.layout(for: id)
        for directory in [layout.sourceDirectory, layout.derivedDataDirectory, layout.resultsDirectory] {
            var isDirectory: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory))
            #expect(isDirectory.boolValue)
        }
        #expect(
            try store.readMeta(id)
                == WorkspaceMeta(
                    sourcePath: "/src/app",
                    branch: "main",
                    createdAt: firstMoment,
                    lastUsedAt: firstMoment,
                    lastResult: nil
                )
        )
    }

    @Test func secondInitializeKeepsCreationTimeAndLastResultButUpdatesUseAndBranch() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try store.initialize(sourcePath: "/src/app", branch: "main", now: firstMoment)
        let lastResult = makeLastResult(finishedAt: firstMoment)
        try store.recordJobFinished(id, result: lastResult)

        _ = try store.initialize(sourcePath: "/src/app", branch: "feature", now: secondMoment)

        let meta = try store.readMeta(id)
        #expect(meta.createdAt == firstMoment)
        #expect(meta.lastResult == lastResult)
        #expect(meta.lastUsedAt == secondMoment)
        #expect(meta.branch == "feature")
    }

    @Test func initializeWithoutBranchKeepsStoredBranch() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try store.initialize(sourcePath: "/src/app", branch: "main", now: firstMoment)

        _ = try store.initialize(sourcePath: "/src/app", branch: nil, now: secondMoment)

        #expect(try store.readMeta(id).branch == "main")
    }

    @Test func initializeStoresTheClientAndKeepsItUnlessANewOneIsGiven() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try store.initialize(sourcePath: "/src/app", branch: nil, client: .ci, now: firstMoment)

        _ = try store.initialize(sourcePath: "/src/app", branch: nil, now: secondMoment)
        #expect(try store.readMeta(id).client == .ci)

        _ = try store.initialize(sourcePath: "/src/app", branch: nil, client: .agent, now: secondMoment)
        #expect(try store.readMeta(id).client == .agent)
    }

    @Test func metaWithoutClientDecodesAsNilAndEncodesTheClientKey() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try store.initialize(sourcePath: "/src/app", branch: nil, now: firstMoment)
        #expect(try store.readMeta(id).client == nil)

        _ = try store.initialize(sourcePath: "/src/app", branch: nil, client: .ci, now: firstMoment)

        #expect(try jsonObject(at: store.layout(for: id).metaFile)["client"] as? String == "ci")
    }

    @Test func listWorkspaceIDsReturnsOnlyWorkspaceFoldersInIDOrder() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let ids = try ["/src/a", "/src/b", "/src/c"].map { try store.initialize(sourcePath: $0, branch: nil, now: firstMoment) }
        let workspaces = root.appending(path: "workspaces", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: workspaces.appending(path: "not-a-workspace-id"), withIntermediateDirectories: true)
        try Data().write(to: workspaces.appending(path: "0123456789abcdef"))
        try FileManager.default.createSymbolicLink(
            atPath: workspaces.appending(path: "fedcba9876543210").path, withDestinationPath: root.path)

        #expect(try store.listWorkspaceIDs() == ids.sorted { $0.rawValue < $1.rawValue })
    }

    @Test func listWorkspaceIDsIsEmptyWithoutWorkspacesFolder() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(try store.listWorkspaceIDs().isEmpty)
    }

    @Test func recordJobStartedUpdatesLastUsedAt() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try store.initialize(sourcePath: "/src/app", branch: nil, now: firstMoment)

        try store.recordJobStarted(id, at: secondMoment)

        #expect(try store.readMeta(id).lastUsedAt == secondMoment)
    }

    @Test func recordJobFinishedStoresLastResultAndUseTime() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try store.initialize(sourcePath: "/src/app", branch: nil, now: firstMoment)
        let lastResult = makeLastResult(finishedAt: secondMoment)

        try store.recordJobFinished(id, result: lastResult)

        let meta = try store.readMeta(id)
        #expect(meta.lastResult == lastResult)
        #expect(meta.lastUsedAt == secondMoment)
    }

    @Test func readMetaOfUnknownWorkspaceThrowsNotFound() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let unknownID = WorkspaceID.forSourcePath("/never/initialized")

        #expect(throws: WorkspaceError.self) { try store.readMeta(unknownID) }
        #expect(WorkspaceError.notFound(unknownID).description.contains("workspace-init"))
    }

    @Test func metaJSONUsesSnakeCaseKeys() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try store.initialize(sourcePath: "/src/app", branch: "main", now: firstMoment)
        try store.recordJobFinished(id, result: makeLastResult(finishedAt: secondMoment))

        let json = try jsonObject(at: store.layout(for: id).metaFile)

        #expect(Set(json.keys) == ["source_path", "branch", "created_at", "last_used_at", "last_result"])
        let lastResult = try #require(json["last_result"] as? [String: Any])
        #expect(Set(lastResult.keys) == ["job_id", "action", "platform", "kind", "outcome", "finished_at"])
        #expect(lastResult["platform"] as? String == "ios-sim")
        #expect(lastResult["outcome"] as? String == "tests_failed")
        #expect(json["created_at"] as? String == "2023-11-14T22:13:20Z")
    }

    @Test func absentBranchAndLastResultAreOmittedFromJSON() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try store.initialize(sourcePath: "/src/app", branch: nil, now: firstMoment)

        let json = try jsonObject(at: store.layout(for: id).metaFile)

        #expect(Set(json.keys) == ["source_path", "created_at", "last_used_at"])
    }
}

private func jsonObject(at file: URL) throws -> [String: Any] {
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
    return try #require(object as? [String: Any])
}
