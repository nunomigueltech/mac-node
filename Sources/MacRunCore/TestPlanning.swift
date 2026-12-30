import Foundation

public struct TestTargetInfo: Equatable, Sendable {
    public let name: String
    public let isUITest: Bool
    /// The app a UI test target tests, relative to the products folder.
    public let appPath: String?

    public init(name: String, isUITest: Bool, appPath: String? = nil) {
        self.name = name
        self.isUITest = isUITest
        self.appPath = appPath
    }
}

public enum TestPlanningError: Error, Equatable, CustomStringConvertible {
    case xctestrunNotFound(directory: String, platform: Platform)
    case multipleXctestruns([String])
    case noTargetsForKind(TestKind, available: [String])
    case unreadable(String)

    public var description: String {
        switch self {
        case .xctestrunNotFound(let directory, let platform):
            return "No fresh .xctestrun file for \(platform.rawValue) in \(directory); build-for-testing did not produce one."
        case .multipleXctestruns(let names):
            return "Found several .xctestrun files (\(names.joined(separator: ", "))); the scheme's test plans are ambiguous."
        case .noTargetsForKind(let kind, let available):
            let availableNames = available.isEmpty ? "none" : available.joined(separator: ", ")
            return "The scheme has no \(kind.rawValue) test targets (targets found: \(availableNames))."
        case .unreadable(let reason):
            return "Cannot read test planning input: \(reason)"
        }
    }
}

public enum TestPlanning {
    private static let xctestrunMetadataKey = "__xctestrun_metadata__"
    private static let testRootMarker = "__TESTROOT__/"
    private static let testConfigurationsKey = "TestConfigurations"
    private static let testTargetsKey = "TestTargets"

    /// The .xctestrun in `productsDirectory` for the platform (file name contains "_macosx" for macos,
    /// "_iphonesimulator" for ios-sim) modified at or after `modifiedSince`.
    public static func findXctestrun(in productsDirectory: URL, platform: Platform, modifiedSince: Date) throws -> URL {
        let fileNameMarker = platform == .macos ? "_macosx" : "_iphonesimulator"
        let entries = try FileManager.default.contentsOfDirectory(
            at: productsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )
        let candidates = entries.filter { entry in
            guard entry.pathExtension == "xctestrun", entry.lastPathComponent.contains(fileNameMarker) else {
                return false
            }
            let modificationDate = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return (modificationDate ?? .distantPast) >= modifiedSince
        }

        switch candidates.count {
        case 0:
            throw TestPlanningError.xctestrunNotFound(directory: productsDirectory.path, platform: platform)
        case 1:
            return candidates[0]
        default:
            throw TestPlanningError.multipleXctestruns(candidates.map(\.lastPathComponent).sorted())
        }
    }

    /// Reads format version 1 (one dictionary per target at the top level, which is what a scheme without
    /// test plans produces) and format version 2 (`TestConfigurations` containing `TestTargets`).
    public static func testTargets(fromXctestrun data: Data) throws -> [TestTargetInfo] {
        let targetDictionaries = targetDictionaries(in: try readXctestrunRoot(data))
        let targets = targetDictionaries.compactMap(makeTargetInfo)
        guard !targets.isEmpty else {
            throw TestPlanningError.unreadable("xctestrun lists no test targets")
        }
        return uniqueTargetsSortedByName(targets)
    }

    /// The file with `variables` added to the environment of the app under test of every UI test target.
    static func addingUITargetAppEnvironment(_ variables: [String: String], to xctestrun: Data) throws -> Data {
        let root = try updatingTargetDictionaries(in: readXctestrunRoot(xctestrun)) { target in
            guard target["UITargetAppPath"] != nil else { return target }
            let environmentKey = "UITargetAppEnvironmentVariables"
            let environment = target[environmentKey] as? [String: Any] ?? [:]
            var target = target
            target[environmentKey] = environment.merging(variables) { _, added in added }
            return target
        }
        return try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
    }

    /// The folders of the products directory that the .xctestrun refers to: the first path component after
    /// `__TESTROOT__/` in every string value, for example `Debug`. Sorted, without duplicates.
    public static func productFolders(fromXctestrun data: Data) throws -> [String] {
        let plist: Any
        do {
            plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        } catch {
            throw TestPlanningError.unreadable("xctestrun is not a property list: \(error.localizedDescription)")
        }
        let folders = Set(collectStrings(in: plist).flatMap(productFolders(inPath:)))
        guard !folders.isEmpty else {
            throw TestPlanningError.unreadable("xctestrun refers to no folder under \(testRootMarker)")
        }
        return folders.sorted()
    }

    /// Identifiers as `xcodebuild -enumerate-tests` prints them, e.g. "Target/Class/testName()".
    public static func testIdentifiers(fromEnumeration data: Data) throws -> [String] {
        let enumeration: TestEnumeration
        do {
            enumeration = try JSONDecoder().decode(TestEnumeration.self, from: data)
        } catch {
            throw TestPlanningError.unreadable("test enumeration is not the expected JSON: \(error.localizedDescription)")
        }
        let identifiers = enumeration.values.flatMap { $0.enabledTests.map(\.identifier) }
        var seenIdentifiers = Set<String>()
        return identifiers.filter { seenIdentifiers.insert($0).inserted }
    }

    public static func performanceTests(in identifiers: [String]) -> [String] {
        identifiers.filter { identifier in
            let testName = identifier.split(separator: "/").last.map(String.init) ?? identifier
            return testName.contains("Performance")
        }
    }

    /// `only` non-empty overrides the kind. `kind` must not be `.package`.
    public static func onlyTesting(kind: TestKind, targets: [TestTargetInfo], only: [String]) throws -> [String] {
        precondition(kind != .package && kind != .hiddenUI, "these kinds do not run their tests through xcodebuild")
        if !only.isEmpty {
            return only
        }

        let selectedTargets = targets.filter { target in
            switch kind {
            case .unit: !target.isUITest
            case .ui: target.isUITest
            case .all, .package, .hiddenUI: true
            }
        }
        guard !selectedTargets.isEmpty else {
            throw TestPlanningError.noTargetsForKind(kind, available: targets.map(\.name))
        }
        return selectedTargets.map(\.name)
    }

    /// How many of the `enumerated` tests ("Target/Class/test()") a run with these selectors is expected to execute:
    /// those selected by `onlyTesting` (all when it is empty), without those named by `skipTesting`. A selector
    /// names a target, a class or a test, with or without the test's parentheses.
    public static func expectedTestCount(among enumerated: [String], onlyTesting: [String], skipTesting: [String]) -> Int {
        return enumerated.filter { identifier in
            let isIncluded = onlyTesting.isEmpty || onlyTesting.contains { isSelected(identifier, by: $0) }
            return isIncluded && !skipTesting.contains { isSelected(identifier, by: $0) }
        }.count
    }

    /// Whether `selector`, which names a target, a class or a test, with or without the test's parentheses, selects
    /// the test `identifier`.
    static func isSelected(_ identifier: String, by selector: String) -> Bool {
        identifier == selector || identifier == "\(selector)()" || identifier.hasPrefix("\(selector)/")
    }

    /// UI tests drive one shared desktop, so they must not run in parallel on macOS. On iOS every run is serial,
    /// because parallel testing clones the destination into ~/Library/Developer/XCTestDevices, outside the simulator pool.
    public static func runsSerially(_ kind: TestKind, platform: Platform) -> Bool {
        switch platform {
        case .iosSimulator: true
        case .macos, .macCatalyst: kind == .ui || kind == .all
        }
    }

    private static func readXctestrunRoot(_ data: Data) throws -> [String: Any] {
        let plist: Any
        do {
            plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        } catch {
            throw TestPlanningError.unreadable("xctestrun is not a property list: \(error.localizedDescription)")
        }
        guard let root = plist as? [String: Any] else {
            throw TestPlanningError.unreadable("xctestrun root is not a dictionary")
        }
        return root
    }

    private static func targetDictionaries(in root: [String: Any]) -> [[String: Any]] {
        if let configurations = root[testConfigurationsKey] as? [[String: Any]] {
            return configurations.flatMap { $0[testTargetsKey] as? [[String: Any]] ?? [] }
        }
        return root
            .filter { $0.key != xctestrunMetadataKey }
            .compactMap { $0.value as? [String: Any] }
    }

    /// `root` with every dictionary that `targetDictionaries(in:)` reads replaced by `update` of it.
    private static func updatingTargetDictionaries(
        in root: [String: Any], _ update: ([String: Any]) -> [String: Any]
    ) -> [String: Any] {
        var updatedRoot = root
        if let configurations = root[testConfigurationsKey] as? [[String: Any]] {
            updatedRoot[testConfigurationsKey] = configurations.map { configuration in
                guard let targets = configuration[testTargetsKey] as? [[String: Any]] else { return configuration }
                var configuration = configuration
                configuration[testTargetsKey] = targets.map(update)
                return configuration
            }
        } else {
            for (key, value) in root where key != xctestrunMetadataKey {
                if let target = value as? [String: Any] { updatedRoot[key] = update(target) }
            }
        }
        return updatedRoot
    }

    private static func collectStrings(in value: Any) -> [String] {
        switch value {
        case let text as String: [text]
        case let array as [Any]: array.flatMap(collectStrings)
        case let dictionary as [String: Any]: dictionary.values.flatMap(collectStrings)
        default: []
        }
    }

    /// A value may hold several paths, for example a search path list separated by colons.
    private static func productFolders(inPath text: String) -> [String] {
        text.components(separatedBy: testRootMarker).dropFirst().compactMap { remainder in
            let folder = remainder.prefix { $0 != "/" && $0 != ":" }
            return folder.isEmpty ? nil : String(folder)
        }
    }

    private static func makeTargetInfo(from target: [String: Any]) -> TestTargetInfo? {
        guard let name = target["BlueprintName"] as? String else { return nil }
        let appPath = (target["UITargetAppPath"] as? String)?.replacingOccurrences(of: testRootMarker, with: "")
        return TestTargetInfo(name: name, isUITest: target["IsUITestBundle"] as? Bool ?? false, appPath: appPath)
    }

    private static func uniqueTargetsSortedByName(_ targets: [TestTargetInfo]) -> [TestTargetInfo] {
        var seenNames = Set<String>()
        return targets
            .filter { seenNames.insert($0.name).inserted }
            .sorted { $0.name < $1.name }
    }
}

private struct TestEnumeration: Decodable {
    struct Plan: Decodable {
        struct Test: Decodable {
            let identifier: String
        }

        let enabledTests: [Test]
    }

    let values: [Plan]
}
