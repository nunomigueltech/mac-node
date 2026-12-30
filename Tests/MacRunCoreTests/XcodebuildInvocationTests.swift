import Foundation
import Testing

@testable import MacRunCore

@Suite struct XcodebuildInvocationTests {
    private func makeContext(platform: Platform) -> XcodebuildContext {
        XcodebuildContext(
            container: .workspace(URL(filePath: "/src/apple/App.xcworkspace")),
            scheme: "App",
            platform: platform,
            derivedDataDirectory: URL(filePath: "/job/dd"),
            packagesDirectory: URL(filePath: "/packages"))
    }

    private let resultBundle = URL(filePath: "/job/build.xcresult")

    private func expectedBuild(action: String, destination: String, signing: [String]) -> [String] {
        [
            action, "-workspace", "/src/apple/App.xcworkspace", "-scheme", "App",
            "-destination", destination,
            "-derivedDataPath", "/job/dd", "-clonedSourcePackagesDirPath", "/packages",
            "-resultBundlePath", "/job/build.xcresult",
            "-skipPackagePluginValidation", "-skipMacroValidation",
        ] + signing
    }

    private let macSigning = [
        "CODE_SIGN_IDENTITY=-", "CODE_SIGN_STYLE=Manual", "DEVELOPMENT_TEAM=", "PROVISIONING_PROFILE_SPECIFIER=",
    ]

    @Test func buildsForMacOS() {
        let arguments = XcodebuildInvocation.build(makeContext(platform: .macos), resultBundle: resultBundle)

        #expect(arguments == expectedBuild(action: "build", destination: "platform=macOS,arch=arm64", signing: macSigning))
    }

    @Test func buildsForIOSSimulatorWithGenericDestination() {
        let arguments = XcodebuildInvocation.build(makeContext(platform: .iosSimulator), resultBundle: resultBundle)

        #expect(arguments == expectedBuild(
            action: "build", destination: "generic/platform=iOS Simulator", signing: ["CODE_SIGNING_ALLOWED=NO"]) + ["ARCHS=arm64"])
    }

    @Test func buildsForMacCatalystByNamingTheSDKInsteadOfADestination() {
        let arguments = XcodebuildInvocation.build(makeContext(platform: .macCatalyst), resultBundle: resultBundle)

        #expect(!arguments.contains("-destination"))
        #expect(arguments.contains("SDK_VARIANT=iosmac"))
        #expect(arguments.contains("SUPPORTS_MACCATALYST=YES"))
        #expect(Array(arguments.suffix(macSigning.count + 1)) == macSigning + ["ARCHS=arm64"])
    }

    @Test(arguments: [
        ("-maccatalyst", true, true),
        // The settings that make a Catalyst build were dropped: an older Catalyst product must not be taken.
        ("", true, false),
        ("-maccatalyst", false, false),
    ])
    func aCatalystBuildNeedsItsOwnCatalystApp(platformSuffix: String, hasApp: Bool, isAccepted: Bool) throws {
        let settings = """
            [{"buildSettings": {"WRAPPER_EXTENSION": "app", "EFFECTIVE_PLATFORM_NAME": "\(platformSuffix)",
              "TARGET_BUILD_DIR": "/Products/Debug\(platformSuffix)", "FULL_PRODUCT_NAME": "App.app"}},
             {"buildSettings": {"WRAPPER_EXTENSION": "framework"}}]
            """

        let problem = try XcodebuildInvocation.findCatalystBuildProblem(buildSettings: Data(settings.utf8)) {
            hasApp && $0 == "/Products/Debug\(platformSuffix)/App.app"
        }

        #expect((problem == nil) == isAccepted)
    }

    @Test func buildsForTestingOnMacOS() {
        let arguments = XcodebuildInvocation.buildForTesting(makeContext(platform: .macos), resultBundle: resultBundle)

        #expect(arguments == expectedBuild(
            action: "build-for-testing", destination: "platform=macOS,arch=arm64",
            signing: macSigning + ["GCC_GENERATE_DEBUGGING_SYMBOLS=NO"]))
    }

    @Test func buildsForTestingOnIOSSimulator() {
        let arguments = XcodebuildInvocation.buildForTesting(
            makeContext(platform: .iosSimulator), resultBundle: resultBundle)

        #expect(arguments == expectedBuild(
            action: "build-for-testing", destination: "generic/platform=iOS Simulator",
            signing: ["CODE_SIGNING_ALLOWED=NO"]) + ["ARCHS=arm64"])
    }

    @Test func destinationUsesSimulatorUDIDWhenGiven() {
        #expect(XcodebuildInvocation.destination(for: .iosSimulator, simulatorUDID: "ABC-123") == "id=ABC-123")
        #expect(XcodebuildInvocation.destination(for: .macos, simulatorUDID: "ABC-123") == "platform=macOS,arch=arm64")
    }

    @Test func enumeratesTestsFromXctestrun() {
        let arguments = XcodebuildInvocation.enumerateTests(
            xctestrun: URL(filePath: "/job/App.xctestrun"), destination: "id=U",
            derivedDataDirectory: URL(filePath: "/job/dd"), outputFile: URL(filePath: "/job/tests.json"))

        #expect(arguments == [
            "test-without-building", "-xctestrun", "/job/App.xctestrun", "-destination", "id=U",
            "-derivedDataPath", "/job/dd", "-enumerate-tests", "-test-enumeration-style", "flat", "-test-enumeration-format", "json",
            "-test-enumeration-output-path", "/job/tests.json",
        ])
    }

    @Test func runsTestsSeriallyWithOnlyAndSkipFilters() {
        let arguments = XcodebuildInvocation.testWithoutBuilding(
            xctestrun: URL(filePath: "/job/App.xctestrun"), destination: "id=U",
            derivedDataDirectory: URL(filePath: "/job/dd"), resultBundle: resultBundle,
            onlyTesting: ["T/A", "T/B"], skipTesting: ["T/C"], isSerial: true, testTimeoutSeconds: nil)

        #expect(arguments == [
            "test-without-building", "-xctestrun", "/job/App.xctestrun", "-destination", "id=U",
            "-derivedDataPath", "/job/dd", "-resultBundlePath", "/job/build.xcresult", "-collect-test-diagnostics", "never",
            "-only-testing:T/A", "-only-testing:T/B", "-skip-testing:T/C",
            "-parallel-testing-enabled", "NO",
        ])
    }

    @Test func runsTestsInParallelWithoutFilters() {
        let arguments = XcodebuildInvocation.testWithoutBuilding(
            xctestrun: URL(filePath: "/job/App.xctestrun"), destination: "id=U",
            derivedDataDirectory: URL(filePath: "/job/dd"), resultBundle: resultBundle,
            onlyTesting: [], skipTesting: [], isSerial: false, testTimeoutSeconds: nil)

        #expect(arguments == [
            "test-without-building", "-xctestrun", "/job/App.xctestrun", "-destination", "id=U",
            "-derivedDataPath", "/job/dd", "-resultBundlePath", "/job/build.xcresult", "-collect-test-diagnostics", "never",
        ])
    }

    @Test(arguments: [300, 45])
    func addsTheTestTimeoutFlagsWhenALimitIsGiven(limitSeconds: Int) {
        let arguments = XcodebuildInvocation.testWithoutBuilding(
            xctestrun: URL(filePath: "/job/App.xctestrun"), destination: "id=U",
            derivedDataDirectory: URL(filePath: "/job/dd"), resultBundle: resultBundle,
            onlyTesting: [], skipTesting: [], isSerial: true, testTimeoutSeconds: limitSeconds)

        #expect(arguments.suffix(6) == [
            "-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", String(limitSeconds),
            "-maximum-test-execution-time-allowance", "600",
        ])
    }

    private func makeSwiftTestArguments(includePerformance: Bool) -> [String] {
        XcodebuildInvocation.swiftTest(
            packageDirectory: URL(filePath: "/src/pkg"), scratchDirectory: URL(filePath: "/job/scratch"),
            cacheDirectory: URL(filePath: "/cache"), xunitOutput: URL(filePath: "/job/x.xml"),
            includePerformance: includePerformance)
    }

    private let swiftTestBase = [
        "swift", "test", "--skip-build", "--package-path", "/src/pkg", "--scratch-path", "/job/scratch",
        "--cache-path", "/cache", "--parallel", "--xunit-output", "/job/x.xml",
    ]

    @Test func swiftBuildTestsCompilesInTheFoldersTheTestRunReads() {
        let arguments = XcodebuildInvocation.swiftBuildTests(
            packageDirectory: URL(filePath: "/src/pkg"), scratchDirectory: URL(filePath: "/job/scratch"),
            cacheDirectory: URL(filePath: "/cache"))

        #expect(arguments == [
            "swift", "build", "--build-tests", "--package-path", "/src/pkg", "--scratch-path", "/job/scratch",
            "--cache-path", "/cache",
        ])
    }

    @Test func swiftTestSkipsPerformanceTestsByDefault() {
        #expect(makeSwiftTestArguments(includePerformance: false) == swiftTestBase + ["--skip", "Performance"])
    }

    @Test func swiftTestIncludesPerformanceTestsWhenRequested() {
        #expect(makeSwiftTestArguments(includePerformance: true) == swiftTestBase)
    }
}
