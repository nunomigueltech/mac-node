import Foundation

public struct XcodebuildContext: Sendable {
    public let container: XcodeContainer
    public let scheme: String
    public let platform: Platform
    public let derivedDataDirectory: URL
    public let packagesDirectory: URL

    public init(
        container: XcodeContainer, scheme: String, platform: Platform,
        derivedDataDirectory: URL, packagesDirectory: URL
    ) {
        self.container = container
        self.scheme = scheme
        self.platform = platform
        self.derivedDataDirectory = derivedDataDirectory
        self.packagesDirectory = packagesDirectory
    }
}

/// Argument lists only; the caller supplies the executable (`xcodebuildPath` or `xcrunPath`).
public enum XcodebuildInvocation {
    public static let xcodebuildPath = "/usr/bin/xcodebuild"
    public static let xcrunPath = "/usr/bin/xcrun"
    public static let defaultTestTimeoutSeconds = 300
    public static let testTimeoutSecondsRange = 1...600

    public static func signingOverrides(for platform: Platform) -> [String] {
        switch platform {
        case .macos, .macCatalyst:
            return [
                "CODE_SIGN_IDENTITY=-", "CODE_SIGN_STYLE=Manual",
                "DEVELOPMENT_TEAM=", "PROVISIONING_PROFILE_SPECIFIER=",
            ]
        case .iosSimulator:
            return ["CODE_SIGNING_ALLOWED=NO"]
        }
    }

    /// A macOS UI test runner runs from the internal stage, but the debug map in its bundle and in the app's
    /// debug dylib points at object files on the build volume. The runner reads them to symbolicate the call
    /// stack of a failure, and macOS would then show a removable-volume prompt nobody answers. Without debug
    /// symbols there is no map. Failure files and lines come from the paths XCTest records, not from debug
    /// info; crash logs of these runs lack line numbers.
    static func debugInfoOverrides(for platform: Platform) -> [String] {
        switch platform {
        case .macos, .macCatalyst: ["GCC_GENERATE_DEBUGGING_SYMBOLS=NO"]
        case .iosSimulator: []
        }
    }

    /// The Mac and its simulators are arm64, so a simulator build needs no x86_64 half. It is set for the build
    /// only, never in the project.
    static func architectureOverrides(for platform: Platform) -> [String] {
        switch platform {
        case .macos: []
        case .iosSimulator, .macCatalyst: ["ARCHS=arm64"]
        }
    }

    public static func destination(for platform: Platform, simulatorUDID: String?) -> String {
        switch platform {
        // A Catalyst build names no destination (see `destinationArguments`), and runs no tests.
        case .macos, .macCatalyst:
            return "platform=macOS,arch=arm64"
        case .iosSimulator:
            guard let simulatorUDID else { return "generic/platform=iOS Simulator" }
            return "id=\(simulatorUDID)"
        }
    }

    public static func build(_ context: XcodebuildContext, resultBundle: URL) -> [String] {
        buildArguments(action: "build", context, resultBundle: resultBundle)
    }

    public static func buildForTesting(_ context: XcodebuildContext, resultBundle: URL) -> [String] {
        buildArguments(action: "build-for-testing", context, resultBundle: resultBundle)
            + debugInfoOverrides(for: context.platform)
    }

    /// Without `-derivedDataPath` every `test-without-building` run adds a folder to
    /// `~/Library/Developer/Xcode/DerivedData`.
    public static func enumerateTests(
        xctestrun: URL, destination: String, derivedDataDirectory: URL, outputFile: URL
    ) -> [String] {
        [
            "test-without-building",
            "-xctestrun", xctestrun.path(percentEncoded: false),
            "-destination", destination,
            "-derivedDataPath", derivedDataDirectory.path(percentEncoded: false),
            "-enumerate-tests",
            "-test-enumeration-style", "flat",
            "-test-enumeration-format", "json",
            "-test-enumeration-output-path", outputFile.path(percentEncoded: false),
        ]
    }

    public static func testWithoutBuilding(
        xctestrun: URL, destination: String, derivedDataDirectory: URL, resultBundle: URL,
        onlyTesting: [String], skipTesting: [String], isSerial: Bool, testTimeoutSeconds: Int?
    ) -> [String] {
        let base = [
            "test-without-building",
            "-xctestrun", xctestrun.path(percentEncoded: false),
            "-destination", destination,
            "-derivedDataPath", derivedDataDirectory.path(percentEncoded: false),
            "-resultBundlePath", resultBundle.path(percentEncoded: false),
            // On failure xcodebuild otherwise runs `simctl diagnose` / `log collect`, which stalls for
            // up to 10 minutes for a non-admin user.
            "-collect-test-diagnostics", "never",
        ]
        let serialFlags = isSerial ? ["-parallel-testing-enabled", "NO"] : []
        return base
            + onlyTesting.map { "-only-testing:\($0)" }
            + skipTesting.map { "-skip-testing:\($0)" }
            + serialFlags
            + testTimeoutFlags(testTimeoutSeconds)
    }

    /// A test that runs past its allowance fails by name; the maximum caps what a test can ask for itself.
    private static func testTimeoutFlags(_ testTimeoutSeconds: Int?) -> [String] {
        guard let testTimeoutSeconds else { return [] }
        return [
            "-test-timeouts-enabled", "YES",
            "-default-test-execution-time-allowance", String(testTimeoutSeconds),
            "-maximum-test-execution-time-allowance", String(testTimeoutSecondsRange.upperBound),
        ]
    }

    public static func swiftBuildTests(packageDirectory: URL, scratchDirectory: URL, cacheDirectory: URL) -> [String] {
        ["swift", "build", "--build-tests"]
            + swiftPMLocations(packageDirectory: packageDirectory, scratchDirectory: scratchDirectory, cacheDirectory: cacheDirectory)
    }

    /// Runs what `swiftBuildTests` built with the same folders, without compiling.
    public static func swiftTest(
        packageDirectory: URL, scratchDirectory: URL, cacheDirectory: URL,
        xunitOutput: URL, includePerformance: Bool
    ) -> [String] {
        let base =
            ["swift", "test", "--skip-build"]
            + swiftPMLocations(packageDirectory: packageDirectory, scratchDirectory: scratchDirectory, cacheDirectory: cacheDirectory)
            + ["--parallel", "--xunit-output", xunitOutput.path(percentEncoded: false)]
        return base + (includePerformance ? [] : ["--skip", "Performance"])
    }

    private static func swiftPMLocations(packageDirectory: URL, scratchDirectory: URL, cacheDirectory: URL) -> [String] {
        [
            "--package-path", packageDirectory.path(percentEncoded: false),
            "--scratch-path", scratchDirectory.path(percentEncoded: false),
            "--cache-path", cacheDirectory.path(percentEncoded: false),
        ]
    }

    /// The settings that a build of this context has, as JSON.
    static func showBuildSettings(_ context: XcodebuildContext) -> [String] {
        ["-showBuildSettings", "-json"] + context.container.xcodebuildArguments + ["-scheme", context.scheme]
            + destinationArguments(for: context.platform) + [
                "-derivedDataPath", context.derivedDataDirectory.path(percentEncoded: false),
                "-clonedSourcePackagesDirPath", context.packagesDirectory.path(percentEncoded: false),
                "-skipPackagePluginValidation",
                "-skipMacroValidation",
            ] + signingOverrides(for: context.platform) + architectureOverrides(for: context.platform)
    }

    /// Why the build with these settings did not produce a Mac Catalyst app, or nil when it did. A passed build alone
    /// says nothing: were the settings of `destinationArguments` dropped, it would build a native app and leave an
    /// older Catalyst one in place.
    static func findCatalystBuildProblem(buildSettings: Data, appExists: (String) -> Bool) throws -> String? {
        struct Target: Decodable { let buildSettings: [String: String] }
        let apps = try JSONDecoder().decode([Target].self, from: buildSettings).map(\.buildSettings)
            .filter { $0["WRAPPER_EXTENSION"] == "app" }
        let isCatalyst = !apps.isEmpty && apps.allSatisfy { settings in
            guard settings["EFFECTIVE_PLATFORM_NAME"] == "-maccatalyst", let directory = settings["TARGET_BUILD_DIR"],
                let name = settings["FULL_PRODUCT_NAME"]
            else { return false }
            return appExists("\(directory)/\(name)")
        }
        guard !isCatalyst else { return nil }
        return "The build passed but produced no Mac Catalyst app: this Xcode may no longer take SDK_VARIANT=iosmac. "
            + "Use --platform ios-sim"
    }

    /// A project that does not list Mac Catalyst has no such destination, so a Catalyst build names the SDK and its
    /// variant and passes what Xcode would set for a project that supports it. No project file changes. `SDK_VARIANT`
    /// is not a documented setting: if an Xcode update drops it, the product lands in `Debug` as a native macOS app.
    private static func destinationArguments(for platform: Platform) -> [String] {
        switch platform {
        case .macos, .iosSimulator:
            ["-destination", destination(for: platform, simulatorUDID: nil)]
        case .macCatalyst:
            [
                "-sdk", "macosx", "SDK_VARIANT=iosmac", "SUPPORTS_MACCATALYST=YES",
                "INFOPLIST_KEY_UIApplicationSceneManifest_Generation=YES",
                "INFOPLIST_KEY_UIApplicationSupportsIndirectInputEvents=YES",
            ]
        }
    }

    private static func buildArguments(
        action: String, _ context: XcodebuildContext, resultBundle: URL
    ) -> [String] {
        [action] + context.container.xcodebuildArguments + [
            "-scheme", context.scheme,
        ] + destinationArguments(for: context.platform) + [
            "-derivedDataPath", context.derivedDataDirectory.path(percentEncoded: false),
            "-clonedSourcePackagesDirPath", context.packagesDirectory.path(percentEncoded: false),
            "-resultBundlePath", resultBundle.path(percentEncoded: false),
            "-skipPackagePluginValidation",
            "-skipMacroValidation",
        ] + signingOverrides(for: context.platform) + architectureOverrides(for: context.platform)
    }
}
