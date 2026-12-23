import Foundation
import Testing
import UICore
import XCDriverCore

@testable import MacRunCore

private let clickArguments = ["click", "--pid", "4321", "--bundle-id", "dev.macnode.fixture", "--app-path", "/Stage/App.app", "--x", "5", "--y", "6"]

private struct ClientFixture {
    let directory: URL
    let client: XCTestDriverClient

    init() throws {
        directory = try makeTemporaryDirectory()
        client = XCTestDriverClient(requestFile: directory.appending(path: DriverWire.requestFileName))
    }

    func removeFiles() { try? FileManager.default.removeItem(at: directory) }

    var hasRequestFile: Bool { FileManager.default.fileExists(atPath: directory.appending(path: DriverWire.requestFileName).path) }
}

struct XCTestDriverClientTests {
    @Test func sendsTheCommandWithAFreshTokenAndReturnsTheAnswer() throws {
        let fixture = try ClientFixture()
        defer { fixture.removeFiles() }
        let driver = FakeXCTestDriver(directory: fixture.directory) {
            DriverResponse(id: $0.id, window: Frame(x: 1, y: 2, width: 3, height: 4))
        }
        driver.start()
        defer { driver.stop() }

        let first = try fixture.client.run(.macui(arguments: clickArguments))
        _ = try fixture.client.run(.hello)

        #expect(first.window == Frame(x: 1, y: 2, width: 3, height: 4))
        let requests = driver.requests
        #expect(requests.map(\.command) == [.macui(arguments: clickArguments), .hello])
        #expect(requests[0].token.count == 64)
        let isHex = requests[0].token.allSatisfy { $0.isHexDigit }
        #expect(isHex)
        #expect(requests[0].token != requests[1].token)
        #expect(requests[0].id != requests[1].id)
        #expect(requests[0].port > 0)
    }

    @Test func writesTheRequestReadableByTheOwnerOnlyAndRemovesItAfterTheCall() throws {
        let fixture = try ClientFixture()
        defer { fixture.removeFiles() }
        let driver = FakeXCTestDriver(directory: fixture.directory)
        driver.start()
        defer { driver.stop() }

        _ = try fixture.client.run(.hello)

        #expect(driver.requests.map(\.command) == [.hello])
        #expect(driver.requestFilePermissions == [0o600])
        #expect(!fixture.hasRequestFile)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appending(path: "request.json.tmp").path))
    }

    @Test func removesTheRequestWhenNobodyAnswers() throws {
        let fixture = try ClientFixture()
        defer { fixture.removeFiles() }

        #expect(throws: XCTestDriverClient.TransportFailure.self) {
            try fixture.client.exchange(.hello, replyTimeoutSeconds: 0.3)
        }

        #expect(!fixture.hasRequestFile)
    }

    @Test func aTransportFailureIsAnInternalFailureThatAdvisesTheMacUIDriver() throws {
        let fixture = try ClientFixture()
        defer { fixture.removeFiles() }
        let driver = FakeXCTestDriver(directory: fixture.directory, token: { _ in "not-the-token" })
        driver.start()
        defer { driver.stop() }

        let error = try #require(throws: CommandLineError.self) {
            try fixture.client.run(.hello)
        }

        #expect(error.exitCode == 70)
        #expect(error.description.contains("did not carry this request's token"))
        #expect(error.description.hasSuffix(XCTestDriverClient.fallbackAdvice))
    }

    @Test func ignoresAReplyThatDoesNotStartWithTheRequestsToken() throws {
        let fixture = try ClientFixture()
        defer { fixture.removeFiles() }
        let driver = FakeXCTestDriver(directory: fixture.directory, token: { _ in "not-the-token" })
        driver.start()
        defer { driver.stop() }

        let error = #expect(throws: XCTestDriverClient.TransportFailure.self) {
            try fixture.client.exchange(.hello)
        }

        #expect(error?.description.contains("did not carry this request's token") == true)
    }

    @Test func refusesAReplyToAnotherRequest() throws {
        let fixture = try ClientFixture()
        defer { fixture.removeFiles() }
        let driver = FakeXCTestDriver(directory: fixture.directory) { _ in DriverResponse(id: "other") }
        driver.start()
        defer { driver.stop() }

        let error = #expect(throws: XCTestDriverClient.TransportFailure.self) {
            try fixture.client.exchange(.hello)
        }

        #expect(error?.description.contains("answered request other") == true)
    }

    @Test func readsABigReplyInPieces() throws {
        let fixture = try ClientFixture()
        defer { fixture.removeFiles() }
        let png = Data(repeating: 7, count: 3_000_000).base64EncodedString()
        let driver = FakeXCTestDriver(directory: fixture.directory) {
            DriverResponse(id: $0.id, pngBase64: png)
        }
        driver.start()
        defer { driver.stop() }

        let response = try fixture.client.run(.macui(arguments: ["capture"]))

        #expect(response.pngBase64 == png)
    }

    @Test func decodeReplyChecksTheTokenLineBeforeTheResponse() throws {
        let request = DriverRequest(id: "r1", port: 1, token: "abc", command: .hello)
        let response = try DriverJSON.encode(DriverResponse(id: "r1"))

        #expect(try XCTestDriverClient.decodeReply(Data("abc\n".utf8) + response, for: request).exitCode == 0)
        #expect(throws: XCTestDriverClient.TransportFailure.self) {
            try XCTestDriverClient.decodeReply(Data("abd\n".utf8) + response, for: request)
        }
        #expect(throws: XCTestDriverClient.TransportFailure.self) {
            try XCTestDriverClient.decodeReply(response, for: request)
        }
        #expect(throws: XCTestDriverClient.TransportFailure.self) {
            try XCTestDriverClient.decodeReply(Data("abc\nnot json\n".utf8), for: request)
        }
    }

    @Test func runReturnsTheAnswerWhateverItsExitCodeIs() throws {
        let fixture = try ClientFixture()
        defer { fixture.removeFiles() }
        let driver = FakeXCTestDriver(directory: fixture.directory) {
            DriverResponse(id: $0.id, exitCode: 77, message: "lands on Finder's window")
        }
        driver.start()
        defer { driver.stop() }

        let response = try fixture.client.run(.macui(arguments: clickArguments))

        #expect(response.exitCode == 77)
        #expect(response.message == "lands on Finder's window")
    }

}

struct XCTestRunFileTests {
    private func makeTestRun(maxSeconds: Int = 1320) throws -> [String: Any] {
        let data = try XCTestRunFile.make(
            fromTemplate: recordedXCTestRunTemplate, driverDirectory: "/stage/s1/driver", maxSeconds: maxSeconds)
        return try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    private func testTarget(of testRun: [String: Any]) throws -> [String: Any] {
        try #require(testRun["MacNodeXCDriverUITests"] as? [String: Any])
    }

    @Test func addsTheDriverFolderAndTheTimeLimitToTheTestEnvironment() throws {
        let target = try testTarget(of: try makeTestRun())

        let environment = try #require(target["TestingEnvironmentVariables"] as? [String: String])
        #expect(environment["MACNODE_XCDRIVER_DIR"] == "/stage/s1/driver")
        #expect(environment["MACNODE_XCDRIVER_MAX_SECONDS"] == "1320")
        #expect(environment["XCODE_SCHEME_NAME"] == "MacNodeXCDriver")
    }

    @Test func leavesTheTestRootForXcodebuildToResolve() throws {
        let target = try testTarget(of: try makeTestRun())

        #expect(target["TestHostPath"] as? String == "__TESTROOT__/Release/MacNodeXCDriverUITests-Runner.app")
        #expect(target["TestBundlePath"] as? String == "__TESTHOST__/Contents/PlugIns/MacNodeXCDriverUITests.xctest")
        let environment = try #require(target["TestingEnvironmentVariables"] as? [String: String])
        #expect(environment["DYLD_LIBRARY_PATH"]?.hasPrefix("__TESTROOT__/Release:") == true)
    }

    @Test func keepsTheTemplatesOtherSettingsAndTypes() throws {
        let testRun = try makeTestRun()

        let target = try testTarget(of: testRun)
        #expect(target["TestTimeoutsEnabled"] as? Bool == false)
        #expect(target["IsUITestBundle"] as? Bool == true)
        #expect(target["DefaultTestExecutionTimeAllowance"] as? Int == 600)
        #expect(target["TestHostBundleIdentifier"] as? String == "com.mac-node.xcdriver.xctrunner")
        let metadata = try #require(testRun["__xctestrun_metadata__"] as? [String: Any])
        #expect(metadata["FormatVersion"] as? Int == 1)
    }

    @Test(arguments: [
        #"<key>UITests</key><dict><key>UITargetAppPath</key><string>A.app</string><key>UITargetAppEnvironmentVariables</key><dict><key>KEPT</key><string>1</string></dict></dict>"#,
        #"<key>TestConfigurations</key><array><dict><key>TestTargets</key><array><dict><key>UITargetAppPath</key><string>A.app</string><key>UITargetAppEnvironmentVariables</key><dict><key>KEPT</key><string>1</string></dict></dict></array></dict></array>"#,
    ])
    func addsVariablesToTheAppUnderTestInBothFormatVersions(body: String) throws {
        let testRun = Data(#"<?xml version="1.0"?><plist version="1.0"><dict>\#(body)</dict></plist>"#.utf8)

        let edited = try XCTestRunFile.addingUITargetAppEnvironment(["ADDED": "2"], to: testRun)

        let root = try #require(PropertyListSerialization.propertyList(from: edited, format: nil) as? [String: Any])
        let configurations = root["TestConfigurations"] as? [[String: Any]]
        let target = try #require(
            root["UITests"] as? [String: Any] ?? (configurations?.first?["TestTargets"] as? [[String: Any]])?.first)
        #expect(target["UITargetAppEnvironmentVariables"] as? [String: String] == ["KEPT": "1", "ADDED": "2"])
    }

    @Test func leavesATargetWithoutAnAppUnderTestAlone() throws {
        let testRun = Data(#"<?xml version="1.0"?><plist version="1.0"><dict><key>UnitTests</key><dict/></dict></plist>"#.utf8)

        let edited = try XCTestRunFile.addingUITargetAppEnvironment(["ADDED": "2"], to: testRun)

        let root = try #require(PropertyListSerialization.propertyList(from: edited, format: nil) as? [String: Any])
        #expect((root["UnitTests"] as? [String: Any])?.isEmpty == true)
    }

    @Test func refusesATemplateWithoutATestTarget() {
        let template = Data(#"<?xml version="1.0"?><plist version="1.0"><dict><key>a</key><string>b</string></dict></plist>"#.utf8)

        #expect(throws: CommandLineError.self) {
            try XCTestRunFile.make(fromTemplate: template, driverDirectory: "/d", maxSeconds: 1)
        }
    }
}
