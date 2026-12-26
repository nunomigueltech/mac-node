import Foundation
import Testing

@testable import MacRunCore

/// Trimmed from the .xctestrun files `xcodebuild build-for-testing` wrote for the fixture app
/// (format version 1: one dictionary per target next to `__xctestrun_metadata__`).
private func fixtureXctestrun(productsFolder: String) -> Data {
    Data(
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0">
        <dict>
            <key>MacNodeFixtureTests</key>
            <dict>
                <key>BlueprintName</key>
                <string>MacNodeFixtureTests</string>
                <key>IsAppHostedTestBundle</key>
                <true/>
                <key>TestHostPath</key>
                <string>__TESTROOT__/\(productsFolder)/MacNodeFixture.app</string>
            </dict>
            <key>MacNodeFixtureUITests</key>
            <dict>
                <key>BlueprintName</key>
                <string>MacNodeFixtureUITests</string>
                <key>IsUITestBundle</key>
                <true/>
                <key>IsXCTRunnerHostedTestBundle</key>
                <true/>
                <key>UITargetAppPath</key>
                <string>__TESTROOT__/\(productsFolder)/MacNodeFixture.app</string>
            </dict>
            <key>__xctestrun_metadata__</key>
            <dict>
                <key>ContainerInfo</key>
                <dict>
                    <key>ContainerName</key>
                    <string>MacNodeFixture</string>
                    <key>SchemeName</key>
                    <string>MacNodeFixture</string>
                </dict>
                <key>FormatVersion</key>
                <integer>1</integer>
            </dict>
        </dict>
        </plist>
        """.utf8
    )
}

/// Output of `xcodebuild test-without-building -enumerate-tests -test-enumeration-style flat
/// -test-enumeration-format json` for the fixture app.
private let fixtureEnumeration = Data(
    """
    {
      "errors" : [

      ],
      "values" : [
        {
          "disabledTests" : [

          ],
          "enabledTests" : [
            {
              "identifier" : "MacNodeFixtureTests/CounterTests/testIncrementAddsOne()"
            },
            {
              "identifier" : "MacNodeFixtureTests/CounterTests/testStartsAtZero()"
            },
            {
              "identifier" : "MacNodeFixtureUITests/MacNodeFixtureUITests/testIncrementUpdatesLabel()"
            },
            {
              "identifier" : "MacNodeFixtureUITests/MacNodeFixtureUITests/testLaunchPerformance()"
            }
          ],
          "testPlan" : "MacNodeFixture"
        }
      ]
    }
    """.utf8
)

private let unitTarget = TestTargetInfo(name: "MacNodeFixtureTests", isUITest: false)
private let uiTarget = TestTargetInfo(name: "MacNodeFixtureUITests", isUITest: true)

// MARK: - xctestrun contents

@Test(arguments: ["Debug", "Debug-iphonesimulator"])
func classifiesUnitAndUITargetsInXctestrun(productsFolder: String) throws {
    let targets = try TestPlanning.testTargets(fromXctestrun: fixtureXctestrun(productsFolder: productsFolder))

    let testedApp = "\(productsFolder)/MacNodeFixture.app"
    #expect(targets == [unitTarget, TestTargetInfo(name: uiTarget.name, isUITest: true, appPath: testedApp)])
}

@Test
func readsTargetsFromFormatVersion2TestConfigurations() throws {
    let data = Data(
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0">
        <dict>
            <key>TestConfigurations</key>
            <array>
                <dict>
                    <key>TestTargets</key>
                    <array>
                        <dict><key>BlueprintName</key><string>AppTests</string></dict>
                        <dict>
                            <key>BlueprintName</key><string>AppUITests</string>
                            <key>IsUITestBundle</key><true/>
                        </dict>
                    </array>
                </dict>
            </array>
            <key>__xctestrun_metadata__</key>
            <dict><key>FormatVersion</key><integer>2</integer></dict>
        </dict>
        </plist>
        """.utf8
    )

    let targets = try TestPlanning.testTargets(fromXctestrun: data)

    #expect(targets == [TestTargetInfo(name: "AppTests", isUITest: false), TestTargetInfo(name: "AppUITests", isUITest: true)])
}

@Test
func rejectsXctestrunThatIsNotAPropertyList() {
    #expect(throws: TestPlanningError.self) {
        try TestPlanning.testTargets(fromXctestrun: Data("not a plist".utf8))
    }
}

// MARK: - finding the xctestrun

private func makeProductsDirectory(files: [(name: String, modified: Date)]) throws -> URL {
    let directory = try makeTemporaryDirectory()
    for file in files {
        let url = directory.appendingPathComponent(file.name)
        try Data().write(to: url)
        try FileManager.default.setAttributes([.modificationDate: file.modified], ofItemAtPath: url.path)
    }
    return directory
}

private let buildStartedAt = Date(timeIntervalSince1970: 1_700_000_000)
private let beforeBuild = buildStartedAt.addingTimeInterval(-3_600)
private let afterBuildStarted = buildStartedAt.addingTimeInterval(60)

@Test
func findsTheFreshXctestrunOfTheRequestedPlatform() throws {
    let directory = try makeProductsDirectory(files: [
        (name: "MacNodeFixture_macosx27.2-arm64.xctestrun", modified: afterBuildStarted),
        (name: "MacNodeFixture_iphonesimulator27.2-arm64-x86_64.xctestrun", modified: afterBuildStarted),
    ])

    let macFile = try TestPlanning.findXctestrun(in: directory, platform: .macos, modifiedSince: buildStartedAt)
    let simulatorFile = try TestPlanning.findXctestrun(in: directory, platform: .iosSimulator, modifiedSince: buildStartedAt)

    #expect(macFile.lastPathComponent == "MacNodeFixture_macosx27.2-arm64.xctestrun")
    #expect(simulatorFile.lastPathComponent == "MacNodeFixture_iphonesimulator27.2-arm64-x86_64.xctestrun")
}

@Test
func ignoresXctestrunFilesOlderThanTheBuild() throws {
    let directory = try makeProductsDirectory(files: [
        (name: "Old_macosx27.1-arm64.xctestrun", modified: beforeBuild),
        (name: "MacNodeFixture_macosx27.2-arm64.xctestrun", modified: afterBuildStarted),
    ])

    let file = try TestPlanning.findXctestrun(in: directory, platform: .macos, modifiedSince: buildStartedAt)

    #expect(file.lastPathComponent == "MacNodeFixture_macosx27.2-arm64.xctestrun")
}

@Test
func reportsMissingXctestrunWhenOnlyStaleOrOtherPlatformFilesExist() throws {
    let directory = try makeProductsDirectory(files: [
        (name: "Old_macosx27.1-arm64.xctestrun", modified: beforeBuild),
        (name: "MacNodeFixture_iphonesimulator27.2-arm64.xctestrun", modified: afterBuildStarted),
    ])

    #expect(throws: TestPlanningError.xctestrunNotFound(directory: directory.path, platform: .macos)) {
        try TestPlanning.findXctestrun(in: directory, platform: .macos, modifiedSince: buildStartedAt)
    }
}

@Test
func reportsAmbiguousXctestrunsWhenTestPlansProduceSeveral() throws {
    let directory = try makeProductsDirectory(files: [
        (name: "App_Unit_macosx27.2-arm64.xctestrun", modified: afterBuildStarted),
        (name: "App_UI_macosx27.2-arm64.xctestrun", modified: afterBuildStarted),
    ])

    #expect(
        throws: TestPlanningError.multipleXctestruns([
            "App_UI_macosx27.2-arm64.xctestrun", "App_Unit_macosx27.2-arm64.xctestrun",
        ])
    ) {
        try TestPlanning.findXctestrun(in: directory, platform: .macos, modifiedSince: buildStartedAt)
    }
}

@Test
func ambiguousXctestrunMessageMentionsTestPlans() {
    let message = TestPlanningError.multipleXctestruns(["a", "b"]).description

    #expect(message.contains("test plans"))
}

// MARK: - app under test environment

@Test(arguments: [
    #"<key>UITests</key><dict><key>UITargetAppPath</key><string>A.app</string><key>UITargetAppEnvironmentVariables</key><dict><key>KEPT</key><string>1</string></dict></dict>"#,
    #"<key>TestConfigurations</key><array><dict><key>TestTargets</key><array><dict><key>UITargetAppPath</key><string>A.app</string><key>UITargetAppEnvironmentVariables</key><dict><key>KEPT</key><string>1</string></dict></dict></array></dict></array>"#,
])
func addsVariablesToTheAppUnderTestInBothFormatVersions(body: String) throws {
    let testRun = Data(#"<?xml version="1.0"?><plist version="1.0"><dict>\#(body)</dict></plist>"#.utf8)

    let edited = try TestPlanning.addingUITargetAppEnvironment(["ADDED": "2"], to: testRun)

    let root = try #require(PropertyListSerialization.propertyList(from: edited, format: nil) as? [String: Any])
    let configurations = root["TestConfigurations"] as? [[String: Any]]
    let target = try #require(
        root["UITests"] as? [String: Any] ?? (configurations?.first?["TestTargets"] as? [[String: Any]])?.first)
    #expect(target["UITargetAppEnvironmentVariables"] as? [String: String] == ["KEPT": "1", "ADDED": "2"])
}

@Test func leavesATargetWithoutAnAppUnderTestAlone() throws {
    let testRun = Data(#"<?xml version="1.0"?><plist version="1.0"><dict><key>UnitTests</key><dict/></dict></plist>"#.utf8)

    let edited = try TestPlanning.addingUITargetAppEnvironment(["ADDED": "2"], to: testRun)

    let root = try #require(PropertyListSerialization.propertyList(from: edited, format: nil) as? [String: Any])
    #expect((root["UnitTests"] as? [String: Any])?.isEmpty == true)
}

// MARK: - enumeration

@Test
func extractsIdentifiersFromEnumeration() throws {
    let identifiers = try TestPlanning.testIdentifiers(fromEnumeration: fixtureEnumeration)

    #expect(
        identifiers == [
            "MacNodeFixtureTests/CounterTests/testIncrementAddsOne()",
            "MacNodeFixtureTests/CounterTests/testStartsAtZero()",
            "MacNodeFixtureUITests/MacNodeFixtureUITests/testIncrementUpdatesLabel()",
            "MacNodeFixtureUITests/MacNodeFixtureUITests/testLaunchPerformance()",
        ]
    )
}

@Test
func rejectsEnumerationThatIsNotTheExpectedJSON() {
    #expect(throws: TestPlanningError.self) {
        try TestPlanning.testIdentifiers(fromEnumeration: Data("{}".utf8))
    }
}

@Test
func findsOnlyPerformanceTests() throws {
    let identifiers = try TestPlanning.testIdentifiers(fromEnumeration: fixtureEnumeration)
        + ["FixtureKitTests.GreetingXCTests/testGreetingPerformance", "PerformanceTests/Suite/testFast()"]

    let performanceTests = TestPlanning.performanceTests(in: identifiers)

    #expect(
        performanceTests == [
            "MacNodeFixtureUITests/MacNodeFixtureUITests/testLaunchPerformance()",
            "FixtureKitTests.GreetingXCTests/testGreetingPerformance",
        ]
    )
}

@Test
func countsTheTestsARunIsExpectedToExecute() {
    let enumerated = ["UI/Login/testA()", "UI/Login/testB()", "UI/Perf/testSpeed()", "Unit/Math/testC()"]

    #expect(TestPlanning.expectedTestCount(among: enumerated, onlyTesting: [], skipTesting: []) == 4)
    #expect(TestPlanning.expectedTestCount(among: enumerated, onlyTesting: ["UI", "Unit"], skipTesting: ["UI/Perf/testSpeed()"]) == 3)
    #expect(TestPlanning.expectedTestCount(among: enumerated, onlyTesting: ["UI/Login"], skipTesting: []) == 2)
    #expect(TestPlanning.expectedTestCount(among: enumerated, onlyTesting: ["Unit/Math/testC"], skipTesting: []) == 1)
    #expect(TestPlanning.expectedTestCount(among: enumerated, onlyTesting: ["Un"], skipTesting: []) == 0)
}

// MARK: - selecting targets

@Test
func unitKindSelectsNonUITargets() throws {
    let names = try TestPlanning.onlyTesting(kind: .unit, targets: [unitTarget, uiTarget], only: [])

    #expect(names == ["MacNodeFixtureTests"])
}

@Test
func uiKindSelectsUITargets() throws {
    let names = try TestPlanning.onlyTesting(kind: .ui, targets: [unitTarget, uiTarget], only: [])

    #expect(names == ["MacNodeFixtureUITests"])
}

@Test
func allKindSelectsEveryTarget() throws {
    let names = try TestPlanning.onlyTesting(kind: .all, targets: [unitTarget, uiTarget], only: [])

    #expect(names == ["MacNodeFixtureTests", "MacNodeFixtureUITests"])
}

@Test
func explicitOnlyOverridesTheKind() throws {
    let only = ["MacNodeFixtureUITests/MacNodeFixtureUITests/testIncrementUpdatesLabel"]

    let names = try TestPlanning.onlyTesting(kind: .unit, targets: [unitTarget, uiTarget], only: only)

    #expect(names == only)
}

@Test
func reportsKindWithoutMatchingTargets() {
    #expect(
        throws: TestPlanningError.noTargetsForKind(.ui, available: ["MacNodeFixtureTests"])
    ) {
        try TestPlanning.onlyTesting(kind: .ui, targets: [unitTarget], only: [])
    }
}

@Test(arguments: [(TestKind.unit, false), (.ui, true), (.all, true)])
func runsMacOSUITestsSerially(kind: TestKind, expectsSerial: Bool) {
    #expect(TestPlanning.runsSerially(kind, platform: .macos) == expectsSerial)
}

@Test(arguments: [TestKind.unit, .ui, .all])
func runsEveryIOSSimulatorTestSerially(kind: TestKind) {
    #expect(TestPlanning.runsSerially(kind, platform: .iosSimulator))
}

@Test
func findsTheProductFoldersAnXctestrunReadsFrom() throws {
    let folders = try TestPlanning.productFolders(fromXctestrun: fixtureXctestrun(productsFolder: "Debug"))

    #expect(folders == ["Debug"])
}

@Test
func findsEveryFolderInPathListsAndNestedValues() throws {
    let data = Data(
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
            <key>App</key><dict>
                <key>TestHostPath</key><string>__TESTROOT__/Release/App.app</string>
                <key>EnvironmentVariables</key><dict>
                    <key>DYLD_FRAMEWORK_PATH</key>
                    <string>__TESTROOT__/Release:__TESTROOT__/Debug/PackageFrameworks</string>
                </dict>
                <key>DependentProductPaths</key><array><string>__TESTROOT__/Other/Helper.app</string></array>
            </dict>
        </dict></plist>
        """.utf8)

    #expect(try TestPlanning.productFolders(fromXctestrun: data) == ["Debug", "Other", "Release"])
}

@Test
func rejectsXctestrunWithoutTestRootPaths() {
    let data = Data("<plist version=\"1.0\"><dict><key>A</key><string>/abs/path</string></dict></plist>".utf8)

    #expect(throws: TestPlanningError.self) { try TestPlanning.productFolders(fromXctestrun: data) }
}
