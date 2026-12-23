import Foundation
import Testing
import XCDriverCore

@testable import MacRunCore

struct SessionKeeperXCTestDriverTests {
    private func finalStatus(_ environment: SessionTestEnvironment, _ id: SessionID) throws -> SessionStatus {
        try environment.store.readStoredStatus(id)
    }

    @Test func startsTheDriverAfterTheAppAndStopsItBeforeTheApp() throws {
        let environment = try SessionTestEnvironment(installsXCTestDriver: true)
        environment.tools.setMacUIGrants(accessibility: false, screenRecording: false)
        let id = try environment.createSession(target: .mac, driver: .xctest)
        let files = environment.store.files(for: id)
        let driver = FakeXCTestDriver(directory: files.xcTestDriverDirectory)
        driver.start()
        defer { driver.stop() }

        #expect(environment.makeKeeper().run(id) == 0)

        let status = try finalStatus(environment, id)
        #expect(status.endReason == .idle)
        let events = environment.events.events
        let launch = try #require(events.firstIndex(of: "macui launch"))
        let xcodebuild = try #require(events.firstIndex(of: "xcodebuild"))
        let terminate = try #require(events.firstIndex(of: "macui terminate"))
        #expect(launch < xcodebuild && xcodebuild < terminate)
        #expect(environment.tools.calls(of: "macui permissions").isEmpty)
        #expect(environment.tools.didXcodebuildEndOnTheStopFile)

        #expect(driver.requests.first?.command == .hello)
        #expect(!FileManager.default.fileExists(atPath: files.internalDirectory.path))
    }

    @Test func runsXcodebuildFromACopyOfTheDriverWithTheSessionsFolderAndTimeLimit() throws {
        let environment = try SessionTestEnvironment(installsXCTestDriver: true)
        let id = try environment.createSession(target: .mac, driver: .xctest)
        let files = environment.store.files(for: id)
        let driver = FakeXCTestDriver(directory: files.xcTestDriverDirectory)
        driver.start()
        defer { driver.stop() }

        _ = environment.makeKeeper().run(id)

        let driverCopies = environment.tools.calls(of: homebrewRsyncPath).map(\.arguments).filter {
            $0.last == files.xcTestDriverProducts.path + "/"
        }
        #expect(driverCopies == [[
            "-a", "--delete", environment.executableDirectory.appending(path: "xcdriver").path + "/",
            files.xcTestDriverProducts.path + "/",
        ]])
        let xcodebuilds = environment.tools.calls(of: XcodebuildInvocation.xcodebuildPath)
        #expect(xcodebuilds.map(\.arguments) == [[
            "test-without-building", "-xctestrun", files.xcTestDriverTestRun.path, "-destination", "platform=macOS",
            "-derivedDataPath", files.xcTestDriverDerivedData.path,
            "-test-timeouts-enabled", "NO", "-resultBundlePath", files.xcTestDriverResultBundle.path,
        ]])
        #expect(xcodebuilds.map(\.environment) == [TemporaryFolder.desktop.environment])
        let testRunData = try #require(environment.tools.testRunsOfXcodebuild.first)
        let testRun = try #require(PropertyListSerialization.propertyList(from: testRunData, format: nil) as? [String: Any])
        let target = try #require(testRun["MacNodeXCDriverUITests"] as? [String: Any])
        let variables = try #require(target["TestingEnvironmentVariables"] as? [String: String])
        #expect(variables["MACNODE_XCDRIVER_DIR"] == files.xcTestDriverDirectory.path)
        #expect(variables["MACNODE_XCDRIVER_MAX_SECONDS"] == "1320")
    }

    @Test func emptiesTheDesktopTemporaryFolderBeforeAndAfterTheSession() throws {
        let environment = try SessionTestEnvironment(installsXCTestDriver: true)
        let id = try environment.createSession(target: .mac, driver: .xctest)
        let driver = FakeXCTestDriver(directory: environment.store.files(for: id).xcTestDriverDirectory)
        driver.start()
        defer { driver.stop() }
        let folder = environment.paths.userTemporaryDirectory.appending(path: "mac-node-desktop")
        try FileManager.default.createDirectory(at: folder.appending(path: "leftover"), withIntermediateDirectories: true)

        _ = environment.makeKeeper(onSleep: {
            if !FileManager.default.fileExists(atPath: folder.appending(path: "leftover").path) {
                try? Data().write(to: folder.appending(path: "written-in-the-session"))
            }
        }).run(id)

        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [".trash"])
    }

    @Test func leavesTheDesktopTemporaryFolderAloneWhenItNeverGotTheDesktop() throws {
        let environment = try SessionTestEnvironment(installsXCTestDriver: true)
        let id = try environment.createSession(target: .mac, driver: .xctest)
        let holder = LockHolder(jobID: "job-1", client: .agent, since: environment.clock.now)
        let desktopLock = try environment.holdResource(.macDesktop, as: holder)
        defer { desktopLock.release() }
        let file = environment.paths.userTemporaryDirectory.appending(path: "mac-node-desktop/of-the-holder")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: file)

        _ = environment.makeKeeper(onSleep: { [store = environment.store] in try? store.requestEnd(id) }).run(id)

        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func endsAsStartFailedBeforeTakingTheDesktopWhenTheDriverIsNotInstalled() throws {
        let environment = try SessionTestEnvironment()
        let id = try environment.createSession(target: .mac, driver: .xctest)

        _ = environment.makeKeeper().run(id)

        let status = try finalStatus(environment, id)
        #expect(status.endReason == .startFailed)
        #expect(status.message == "The XCTest driver is not installed beside mac-run (/opt/test-bin/xcdriver/MacNodeXCDriver.xctestrun). " + XCTestDriverClient.fallbackAdvice)
        #expect(status.resource == nil)
        #expect(environment.tools.calls(of: "macui launch").isEmpty)
    }

    @Test func endsAsStartFailedWithTheEndOfTheLogWhenXcodebuildExits() throws {
        let environment = try SessionTestEnvironment(installsXCTestDriver: true)
        environment.tools.setXcodebuildBehavior(.exits(status: 65, output: "one\nerror: no runner found\n"))
        let id = try environment.createSession(target: .mac, driver: .xctest)

        _ = environment.makeKeeper().run(id)

        let status = try finalStatus(environment, id)
        #expect(status.endReason == .startFailed)
        #expect(
            status.message
                == "The XCTest driver did not start: xcodebuild exited with status 65; xcodebuild.log ends: one | error: no runner found. "
                + XCTestDriverClient.fallbackAdvice)
        #expect(environment.tools.calls(of: "macui terminate").count == 1)
    }
}
