import Foundation

/// The app a macui command may act on, as recorded by the session.
public struct ExpectedTarget: Equatable, Sendable {
    public let pid: Int32
    public let bundleID: String
    public let appPath: String

    public init(pid: Int32, bundleID: String, appPath: String) {
        self.pid = pid
        self.bundleID = bundleID
        self.appPath = appPath
    }

    public var displayName: String {
        URL(filePath: appPath).deletingPathExtension().lastPathComponent
    }
}

public struct ObservedProcess: Equatable, Sendable {
    public let pid: Int32
    public let bundleID: String?
    /// The executable's real path (symlinks resolved).
    public let executablePath: String?

    public init(pid: Int32, bundleID: String?, executablePath: String?) {
        self.pid = pid
        self.bundleID = bundleID
        self.executablePath = executablePath
    }
}

public struct WindowInfo: Equatable, Sendable {
    public let windowID: UInt32
    public let ownerPID: Int32
    public let ownerName: String
    public let layer: Int
    public let bounds: Frame

    public init(windowID: UInt32 = 0, ownerPID: Int32, ownerName: String, layer: Int, bounds: Frame) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.ownerName = ownerName
        self.layer = layer
        self.bounds = bounds
    }
}

/// Decides whether macui may touch a process, a screen point or an accessibility element.
/// Every refusal is `MacUIError.refused`, which macui reports as exit code 77.
public enum TargetGuard {
    private static let normalWindowLayer = 0

    /// The process must be running, carry the expected bundle id and run an executable inside the app bundle.
    public static func checkIdentity(of observed: ObservedProcess?, expected: ExpectedTarget) throws {
        guard let observed, observed.pid == expected.pid else {
            throw MacUIError.refused("Process \(expected.pid) is not running")
        }
        guard observed.bundleID == expected.bundleID else {
            throw MacUIError.refused(
                "Process \(expected.pid) has bundle id \(observed.bundleID ?? "none"), expected \(expected.bundleID)")
        }
        let appPrefix = expected.appPath.hasSuffix("/") ? expected.appPath : expected.appPath + "/"
        guard let executablePath = observed.executablePath, executablePath.hasPrefix(appPrefix) else {
            throw MacUIError.refused(
                "Process \(expected.pid) runs \(observed.executablePath ?? "an unknown executable"), outside \(expected.appPath)"
            )
        }
    }

    /// The topmost window under `screenPoint` must be a normal window of the target. `windows` is front to back.
    public static func checkPoint(_ screenPoint: Point, windows: [WindowInfo], expected: ExpectedTarget) throws {
        for window in windows where window.bounds.contains(screenPoint) {
            let isTargetWindow = window.ownerPID == expected.pid
            if window.layer == normalWindowLayer {
                if isTargetWindow { return }
                throw MacUIError.refused(
                    "Point \(describe(screenPoint)) lands on \(window.ownerName)'s window, not on a window of \(expected.displayName)"
                )
            }
            if !isTargetWindow {
                throw MacUIError.refused(
                    "Point \(describe(screenPoint)) is covered by \(window.ownerName)'s window at layer \(window.layer) in front of \(expected.displayName)"
                )
            }
        }
        throw MacUIError.refused("Point \(describe(screenPoint)) is not on a window of \(expected.displayName)")
    }

    public static func checkElementOwnership(elementPID: Int32, expected: ExpectedTarget) throws {
        guard elementPID == expected.pid else {
            throw MacUIError.refused(
                "The element belongs to process \(elementPID), not to \(expected.displayName) (process \(expected.pid))")
        }
    }

    /// The target's frontmost normal window, or nil when it has none on screen. `windows` is front to back.
    public static func frontmostWindow(of expected: ExpectedTarget, in windows: [WindowInfo]) -> WindowInfo? {
        windows.first { $0.ownerPID == expected.pid && $0.layer == normalWindowLayer }
    }

    private static func describe(_ point: Point) -> String {
        "(\(Int(point.x.rounded())), \(Int(point.y.rounded())))"
    }
}
