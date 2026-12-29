import Foundation

/// The app a session drives: the product of the workspace's last build, not a copy of it.
struct BuiltApp: Equatable {
    /// The real path of the `.app` directory.
    let path: String
    let bundleID: String
    let executableName: String
}

enum BuiltAppError: Error, Equatable, CustomStringConvertible {
    case noApp(productsDirectory: String)
    case ambiguous(productsDirectory: String, candidates: [String])
    case unreadableInfoPlist(appPath: String, problem: String)

    var description: String {
        switch self {
        case .noApp(let productsDirectory):
            "No app in \(productsDirectory); build it with mac_build first"
        case .ambiguous(let productsDirectory, let candidates):
            "Several apps in \(productsDirectory): \(candidates.joined(separator: ", ")); "
                + "build with a scheme named like the app you want, or remove the others"
        case .unreadableInfoPlist(let appPath, let problem):
            "Cannot read the Info.plist of \(appPath): \(problem)"
        }
    }
}

enum BuiltAppLocation {
    private static let appSuffix = ".app"
    private static let uiTestRunnerSuffix = "-Runner.app"

    static func productsDirectory(derivedData: URL, platform: Platform) -> URL {
        let configurationDirectory =
            switch platform {
            case .macos: "Debug"
            case .iosSimulator: "Debug-iphonesimulator"
            case .macCatalyst: "Debug-maccatalyst"
            }
        return derivedData.appending(path: "Build/Products/\(configurationDirectory)", directoryHint: .isDirectory)
    }

    /// Picks the app among the entry names of the products directory: `*.app` without UI test runners;
    /// with several, the one named like the job's scheme.
    static func chooseAppName(among entryNames: [String], scheme: String?, productsDirectory: String) throws -> String {
        let candidates = entryNames
            .filter { $0.hasSuffix(appSuffix) && !$0.hasSuffix(uiTestRunnerSuffix) }
            .sorted()
        switch candidates.count {
        case 0: throw BuiltAppError.noApp(productsDirectory: productsDirectory)
        case 1: return candidates[0]
        default:
            if let scheme, candidates.contains("\(scheme)\(appSuffix)") { return "\(scheme)\(appSuffix)" }
            throw BuiltAppError.ambiguous(productsDirectory: productsDirectory, candidates: candidates)
        }
    }

    /// Where the Info.plist lives: `Contents/Info.plist` in a macOS or Mac Catalyst bundle, `Info.plist` in an iOS one.
    static func infoPlistURL(ofApp appURL: URL, platform: Platform) -> URL {
        switch platform {
        case .macos, .macCatalyst: appURL.appending(path: "Contents/Info.plist")
        case .iosSimulator: appURL.appending(path: "Info.plist")
        }
    }

    static func parseInfoPlist(_ data: Data, appPath: String) throws -> (bundleID: String, executableName: String) {
        let plist: Any
        do {
            plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        } catch {
            throw BuiltAppError.unreadableInfoPlist(appPath: appPath, problem: describeForUser(error))
        }
        let entries = plist as? [String: Any]
        guard let bundleID = entries?["CFBundleIdentifier"] as? String, !bundleID.isEmpty else {
            throw BuiltAppError.unreadableInfoPlist(appPath: appPath, problem: "it has no CFBundleIdentifier")
        }
        guard let executableName = entries?["CFBundleExecutable"] as? String, !executableName.isEmpty else {
            throw BuiltAppError.unreadableInfoPlist(appPath: appPath, problem: "it has no CFBundleExecutable")
        }
        return (bundleID, executableName)
    }

    /// Reads the products directory and the app's Info.plist.
    static func locate(derivedData: URL, platform: Platform, scheme: String?) throws -> BuiltApp {
        let productsDirectory = productsDirectory(derivedData: derivedData, platform: platform)
        let productsPath = productsDirectory.path
        let entryNames = (try? FileManager.default.contentsOfDirectory(atPath: productsPath)) ?? []
        let appName = try chooseAppName(among: entryNames, scheme: scheme, productsDirectory: productsPath)

        let appURL = productsDirectory.appending(path: appName, directoryHint: .isDirectory).resolvingSymlinksInPath()
        let infoPlist = infoPlistURL(ofApp: appURL, platform: platform)
        let plistData: Data
        do {
            plistData = try Data(contentsOf: infoPlist)
        } catch {
            throw BuiltAppError.unreadableInfoPlist(
                appPath: appURL.path, problem: describeForUser(error))
        }
        let appPath = appURL.path
        let identity = try parseInfoPlist(plistData, appPath: appPath)
        return BuiltApp(path: appPath, bundleID: identity.bundleID, executableName: identity.executableName)
    }
}
