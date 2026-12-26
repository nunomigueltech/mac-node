import Foundation
import LiveCopyCore
import Testing

/// A "copy" that reads nothing and never ends stands for an app that hangs.
struct CopyQuitTests {
    private func startHungCopy() throws -> (copy: SpawnedCopy, directory: URL) {
        let directory = try makeTemporaryDirectory()
        let files = CopyFiles(
            requestFIFO: directory.appending(path: "fifo"), replyFile: directory.appending(path: "replies"),
            harnessLog: directory.appending(path: "log"))
        let launch = CopyLaunch(
            executable: URL(filePath: "/bin/sleep"), arguments: ["60"], harness: URL(filePath: "/dev/null"),
            limitSeconds: 60)
        return (try launch.spawn(files: files), directory)
    }

    private func measureSeconds(_ work: () -> Void) -> TimeInterval {
        let start = Date()
        work()
        return Date().timeIntervalSince(start)
    }

    @Test func killsACopyThatDoesNotQuitWithinOneExitWait() throws {
        let (copy, directory) = try startHungCopy()
        defer { try? FileManager.default.removeItem(at: directory) }
        var isKilled = false

        let seconds = measureSeconds { isKilled = copy.quit(log: { _ in }, isAbandoned: { false }) }

        #expect(isKilled)
        #expect(seconds < CopyWaits.exitSeconds + 2)
    }

    @Test func killsAtOnceWhenTheWaitIsAbandoned() throws {
        let (copy, directory) = try startHungCopy()
        defer { try? FileManager.default.removeItem(at: directory) }
        var isKilled = false

        let seconds = measureSeconds { isKilled = copy.quit(log: { _ in }, isAbandoned: { true }) }

        #expect(isKilled)
        #expect(seconds < 2)
    }
}
