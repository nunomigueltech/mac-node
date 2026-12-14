import Foundation
import Testing

@testable import MacRunCore

private let submittedAt = Date(timeIntervalSince1970: 1_700_000_000)

private func makeJob(in store: JobStore) throws -> JobID {
    try store.create(
        JobRequest(
            workspaceID: "0123456789abcdef",
            action: .build,
            platform: .macos,
            kind: nil,
            subdir: nil,
            workspaceFile: nil,
            project: nil,
            scheme: nil,
            device: nil,
            only: [],
            includePerformance: false,
            client: .agent,
            lockWaitSeconds: 60,
            submittedAt: submittedAt
        ),
        now: submittedAt
    )
}

private func waitForFile(_ file: URL, timeout: TimeInterval) -> String? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let contents = try? String(contentsOf: file, encoding: .utf8), !contents.isEmpty {
            return contents
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
    return nil
}

@Suite struct JobLauncherTests {
    @Test func labelIsPrefixedWithJobID() throws {
        let id = try #require(JobID(validating: "20231114-221320-abcdef"))

        #expect(JobLauncher.label(for: id) == "dev.macnode.job.20231114-221320-abcdef")
    }

    @Test func plistDescribesRunJobCommandInAquaSession() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(paths: MacTestPaths(root: root))
        let id = try makeJob(in: store)
        let launcher = JobLauncher(store: store)

        let data = try launcher.makePlist(for: id, executablePath: "/opt/bin/mac-run")

        let plist = try #require(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let logPath = store.files(for: id).log.path
        #expect(Set(plist.keys) == [
            "Label", "ProgramArguments", "RunAtLoad", "LaunchOnlyOnce", "ExitTimeOut", "ProcessType",
            "EnvironmentVariables", "StandardOutPath", "StandardErrorPath",
        ])
        #expect(plist["Label"] as? String == "dev.macnode.job.\(id)")
        #expect(plist["ProgramArguments"] as? [String] == ["/opt/bin/mac-run", "run-job", id.rawValue])
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect(plist["LaunchOnlyOnce"] as? Bool == true)
        #expect(plist["ExitTimeOut"] as? Int == 20)
        #expect(plist["ProcessType"] as? String == "Interactive")
        #expect(
            plist["EnvironmentVariables"] as? [String: String] == ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"])
        #expect(plist["StandardOutPath"] as? String == logPath)
        #expect(plist["StandardErrorPath"] as? String == logPath)
    }

    @Test func launchRunsExecutableWithRunJobArgumentsInLaunchd() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(paths: MacTestPaths(root: root))
        let id = try makeJob(in: store)
        let launcher = JobLauncher(store: store)
        defer { _ = try? launcher.stop(id) }

        let outputFile = root.appending(path: "arguments.txt")
        let script = root.appending(path: "fake-mac-run.sh")
        try "#!/bin/sh\necho \"$@\" > '\(outputFile.path)'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        try launcher.launch(id, executablePath: script.path)

        let output = waitForFile(outputFile, timeout: 10)
        #expect(output?.contains("run-job \(id)") == true)
        _ = try launcher.stop(id)
    }

    @Test func stopOfUnknownJobReturnsFalse() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = JobLauncher(store: JobStore(paths: MacTestPaths(root: root)))

        #expect(try launcher.stop(JobID.generate(now: submittedAt)) == false)
    }
}
