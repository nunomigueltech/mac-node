import Foundation
import Testing

@testable import MacRunCore

struct BuiltAppLocationTests {
    private let products = "/ws/DerivedData/Build/Products/Debug"

    private func choose(_ names: [String], scheme: String? = nil) throws -> String {
        try BuiltAppLocation.chooseAppName(among: names, scheme: scheme, productsDirectory: products)
    }

    @Test func choosesTheOnlyApp() throws {
        #expect(try choose(["Fixture.app", "Fixture.app.dSYM", "Fixture.swiftmodule", "libfoo.a"]) == "Fixture.app")
    }

    @Test func ignoresUITestRunners() throws {
        #expect(try choose(["FixtureUITests-Runner.app", "Fixture.app"]) == "Fixture.app")
    }

    @Test func choosesTheAppNamedLikeTheSchemeAmongSeveral() throws {
        #expect(try choose(["Helper.app", "Fixture.app"], scheme: "Fixture") == "Fixture.app")
    }

    @Test func listsTheCandidatesWhenSeveralAppsHaveNoMatchingScheme() {
        let error = #expect(throws: BuiltAppError.self) { try choose(["Helper.app", "Fixture.app"], scheme: "Other") }

        #expect(error == .ambiguous(productsDirectory: products, candidates: ["Fixture.app", "Helper.app"]))
        #expect(error?.description.contains("Fixture.app, Helper.app") == true)
    }

    @Test func listsTheCandidatesWhenSeveralAppsAndNoScheme() {
        #expect(throws: BuiltAppError.self) { try choose(["B.app", "A.app"]) }
    }

    @Test func askForABuildWhenThereIsNoApp() {
        let error = #expect(throws: BuiltAppError.self) { try choose(["Fixture.swiftmodule", "X-Runner.app"]) }

        #expect(error?.description == "No app in \(products); build it with mac_build first")
    }

    @Test func productsDirectoryDependsOnThePlatform() {
        let derivedData = URL(filePath: "/ws/DerivedData", directoryHint: .isDirectory)

        #expect(BuiltAppLocation.productsDirectory(derivedData: derivedData, platform: .macos).path == products)
        #expect(BuiltAppLocation.productsDirectory(derivedData: derivedData, platform: .iosSimulator).path
            == "/ws/DerivedData/Build/Products/Debug-iphonesimulator")
        #expect(BuiltAppLocation.productsDirectory(derivedData: derivedData, platform: .macCatalyst).path
            == "/ws/DerivedData/Build/Products/Debug-maccatalyst")
    }

    @Test func infoPlistLivesInContentsOnMacOnly() {
        let app = URL(filePath: "/p/Fixture.app", directoryHint: .isDirectory)

        #expect(BuiltAppLocation.infoPlistURL(ofApp: app, platform: .macos).path == "/p/Fixture.app/Contents/Info.plist")
        #expect(BuiltAppLocation.infoPlistURL(ofApp: app, platform: .macCatalyst).path == "/p/Fixture.app/Contents/Info.plist")
        #expect(BuiltAppLocation.infoPlistURL(ofApp: app, platform: .iosSimulator).path == "/p/Fixture.app/Info.plist")
    }

    @Test func readsTheBundleIdentifierAndExecutableFromAPlist() throws {
        let data = try plist(["CFBundleIdentifier": "dev.macnode.fixture", "CFBundleExecutable": "Fixture"])

        let identity = try BuiltAppLocation.parseInfoPlist(data, appPath: "/p/Fixture.app")

        #expect(identity.bundleID == "dev.macnode.fixture")
        #expect(identity.executableName == "Fixture")
    }

    @Test func rejectsAPlistWithoutTheKeys() throws {
        let missingExecutable = try plist(["CFBundleIdentifier": "a.b"])
        let missingIdentifier = try plist(["CFBundleExecutable": "X"])

        #expect(throws: BuiltAppError.self) { try BuiltAppLocation.parseInfoPlist(missingExecutable, appPath: "/p") }
        #expect(throws: BuiltAppError.self) { try BuiltAppLocation.parseInfoPlist(missingIdentifier, appPath: "/p") }
        #expect(throws: BuiltAppError.self) { try BuiltAppLocation.parseInfoPlist(Data("junk".utf8), appPath: "/p") }
    }

    // MARK: Reading the disk

    private func plist(_ entries: [String: String]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: entries, format: .xml, options: 0)
    }

    private func makeApp(
        named name: String, in productsDirectory: URL, platform: Platform, identifier: String, executable: String
    ) throws {
        let app = productsDirectory.appending(path: name, directoryHint: .isDirectory)
        let plistURL = BuiltAppLocation.infoPlistURL(ofApp: app, platform: platform)
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try plist(["CFBundleIdentifier": identifier, "CFBundleExecutable": executable]).write(to: plistURL)
    }

    @Test(arguments: [Platform.macos, Platform.iosSimulator])
    func locatesTheBuiltAppAndReadsItsPlist(platform: Platform) throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let derivedData = root.appending(path: "DerivedData", directoryHint: .isDirectory)
        let products = BuiltAppLocation.productsDirectory(derivedData: derivedData, platform: platform)
        try makeApp(named: "Fixture.app", in: products, platform: platform, identifier: "dev.macnode.fixture", executable: "Fixture")
        try makeApp(named: "FixtureUITests-Runner.app", in: products, platform: platform, identifier: "x.runner", executable: "Runner")

        let app = try BuiltAppLocation.locate(derivedData: derivedData, platform: platform, scheme: nil)

        #expect(app.bundleID == "dev.macnode.fixture")
        #expect(app.executableName == "Fixture")
        #expect(app.path == products.appending(path: "Fixture.app").resolvingSymlinksInPath().path)
    }

    @Test func reportsAnAppWithoutAnInfoPlist() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let derivedData = root.appending(path: "DerivedData", directoryHint: .isDirectory)
        let products = BuiltAppLocation.productsDirectory(derivedData: derivedData, platform: .macos)
        try FileManager.default.createDirectory(
            at: products.appending(path: "Fixture.app", directoryHint: .isDirectory), withIntermediateDirectories: true)

        let error = #expect(throws: BuiltAppError.self) {
            try BuiltAppLocation.locate(derivedData: derivedData, platform: .macos, scheme: nil)
        }

        #expect(error?.description.contains("Cannot read the Info.plist") == true)
    }

    @Test func asksForABuildWhenTheProductsDirectoryIsMissing() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let error = #expect(throws: BuiltAppError.self) {
            try BuiltAppLocation.locate(derivedData: root, platform: .macos, scheme: nil)
        }

        #expect(error?.description.contains("build it with mac_build first") == true)
    }
}
