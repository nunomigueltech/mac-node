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

/// What an accessibility hit test found at a screen point.
public enum ElementHit: Equatable, Sendable {
    case element(pid: Int32)
    case failed(errorCode: Int32)
}

/// Decides whether macui may touch a process, a screen point or an accessibility element.
/// Every refusal is `MacUIError.refused`, which macui reports as exit code 77.
public enum TargetGuard {
    static let normalWindowLayer = 0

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

    /// The topmost window under `screenPoint` that is normal (layer 0) or in the target's capture area must be a
    /// window of the target. The area's windows count at any layer, because a popover sticking out of the
    /// target's window is not at layer 0; a window of the target that is neither in the area nor normal does not
    /// excuse a point over another app. Other windows at other layers are not looked at: the Dock and
    /// Notification Center keep full-display overlays that take no clicks, so `checkHitElement` decides what
    /// really covers the point. `windows` is front to back.
    public static func checkPoint(_ screenPoint: Point, windows: [WindowInfo], expected: ExpectedTarget) throws {
        let areaWindows = CaptureArea.find(of: expected, in: windows, screens: [])?.windows ?? []
        let topWindow = windows.first {
            ($0.layer == normalWindowLayer || areaWindows.contains($0)) && $0.bounds.contains(screenPoint)
        }
        guard let topWindow else {
            throw MacUIError.refused("Point \(describe(screenPoint)) is not on a window of \(expected.displayName)")
        }
        guard topWindow.ownerPID == expected.pid else {
            throw MacUIError.refused(
                "Point \(describe(screenPoint)) lands on \(topWindow.ownerName)'s window, not on a window of \(expected.displayName)"
            )
        }
    }

    /// The accessibility element the window server reports under `screenPoint` must belong to the target.
    /// `ownerName` names a process for the message and is only called on a mismatch.
    public static func checkHitElement(
        _ hit: ElementHit, at screenPoint: Point, expected: ExpectedTarget, ownerName: (Int32) -> String
    ) throws {
        switch hit {
        case .element(let pid) where pid == expected.pid:
            return
        case .element(let pid):
            throw MacUIError.refused(
                "Point \(describe(screenPoint)) lands on \(ownerName(pid))'s element, not on \(expected.displayName)")
        case .failed(let errorCode):
            throw MacUIError.refused(
                "Cannot tell what is at point \(describe(screenPoint)): accessibility error \(errorCode)")
        }
    }

    public static func checkElementOwnership(elementPID: Int32, expected: ExpectedTarget) throws {
        guard elementPID == expected.pid else {
            throw MacUIError.refused(
                "The element belongs to process \(elementPID), not to \(expected.displayName) (process \(expected.pid))")
        }
    }

    private static func describe(_ point: Point) -> String {
        "(\(Int(point.x.rounded())), \(Int(point.y.rounded())))"
    }
}
