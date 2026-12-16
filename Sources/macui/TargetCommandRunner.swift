import Foundation
import UICore

/// Result of a target-bound command; only the fields the command produces are set.
struct TargetCommandOutput: Encodable {
    var action: String
    var method: String?
    var window: Frame?
    var tree: [AccessibilityNode]?
}

/// Runs one target-bound command: the checks of `TargetAction.requiredChecks` in order, then the action.
struct TargetCommandRunner {
    let target: ExpectedTarget

    func run(_ action: TargetAction) async throws -> TargetCommandOutput {
        var verifiedScreenPoint: Point?
        for check in action.requiredChecks {
            switch check {
            case .identity: try checkIdentity()
            case .pointOnTargetWindow: verifiedScreenPoint = try checkPoint(of: action)
            case .accessibilityPermission: try Permissions.requireAccessibility()
            case .screenRecordingPermission: try Permissions.requireScreenRecording()
            case .elementAtPointOnTarget:
                try AccessibilityAdapter(target: target).checkElementAtPoint(try requirePoint(verifiedScreenPoint))
            }
        }
        return try await perform(action, verifiedScreenPoint: verifiedScreenPoint)
    }

    private func checkIdentity() throws {
        let appURL = URL(filePath: target.appPath).resolvingSymlinksInPath()
        let resolvedTarget = ExpectedTarget(pid: target.pid, bundleID: target.bundleID, appPath: appURL.path)
        try TargetGuard.checkIdentity(of: ProcessObservation.observe(pid: target.pid), expected: resolvedTarget)
    }

    /// Converts the command's window-relative point to a screen point and checks it. A scroll without
    /// a point aims at the middle of the window.
    private func checkPoint(of action: TargetAction) throws -> Point {
        let windows = WindowListing.currentWindows()
        guard let window = TargetGuard.frontmostWindow(of: target, in: windows) else {
            throw MacUIError.refused("\(target.displayName) has no window on screen")
        }
        let screenPoint = Self.screenPoint(of: action, in: window.bounds)
        try TargetGuard.checkPoint(screenPoint, windows: windows, expected: target)
        return screenPoint
    }

    /// The two checks before a click at `screenPoint`: it lies on the target's window, and the element there is the target's.
    private func checkScreenPoint(_ screenPoint: Point) throws {
        try TargetGuard.checkPoint(screenPoint, windows: WindowListing.currentWindows(), expected: target)
        try AccessibilityAdapter(target: target).checkElementAtPoint(screenPoint)
    }

    private static func screenPoint(of action: TargetAction, in windowFrame: Frame) -> Point {
        let windowPoint: Point?
        switch action {
        case .click(let point): windowPoint = point
        case .scroll(_, _, let point): windowPoint = point
        default: windowPoint = nil
        }
        guard let windowPoint else { return windowFrame.center }
        return Point(x: windowFrame.x + windowPoint.x, y: windowFrame.y + windowPoint.y)
    }

    private func perform(_ action: TargetAction, verifiedScreenPoint: Point?) async throws -> TargetCommandOutput {
        switch action {
        case .terminate:
            try AppLifecycle.terminate(pid: target.pid)
            return TargetCommandOutput(action: "terminate")
        case .capture(let outputPath): return try await capture(to: outputPath)
        case .tree(let maxDepth):
            let tree = AccessibilityAdapter(target: target).readTree(maxDepth: maxDepth)
            let window = TargetGuard.frontmostWindow(of: target, in: WindowListing.currentWindows())
            return TargetCommandOutput(action: "tree", window: window?.bounds, tree: tree.roots)
        case .press(let query): return try press(query)
        case .click:
            try EventPosting.click(at: try requirePoint(verifiedScreenPoint))
            return TargetCommandOutput(action: "click")
        case .type(let textFilePath):
            let text = try String(contentsOfFile: textFilePath, encoding: .utf8)
            try EventPosting.type(text, toPID: target.pid)
            return TargetCommandOutput(action: "type")
        case .key(let key, let modifiers):
            try EventPosting.pressKey(key, modifiers: modifiers, toPID: target.pid)
            return TargetCommandOutput(action: "key")
        case .scroll(let direction, let amount, _):
            try EventPosting.scroll(direction, amount: amount, at: try requirePoint(verifiedScreenPoint))
            return TargetCommandOutput(action: "scroll")
        case .menu(let items):
            try AccessibilityAdapter(target: target).selectMenuItem(items)
            return TargetCommandOutput(action: "menu")
        case .resize(let width, let height):
            try AccessibilityAdapter(target: target).resizeMainWindow(to: Size(width: Double(width), height: Double(height)))
            return TargetCommandOutput(action: "resize")
        }
    }

    private func capture(to outputPath: String) async throws -> TargetCommandOutput {
        guard let window = TargetGuard.frontmostWindow(of: target, in: WindowListing.currentWindows()) else {
            throw MacUIError.refused("\(target.displayName) has no window on screen")
        }
        try await ScreenCapture.capture(
            windowID: window.windowID, size: Size(width: window.bounds.width, height: window.bounds.height),
            to: outputPath)
        return TargetCommandOutput(action: "capture", window: window.bounds)
    }

    private func press(_ query: ElementQuery) throws -> TargetCommandOutput {
        switch try AccessibilityAdapter(target: target).press(query) {
        case .pressed:
            return TargetCommandOutput(action: "press", method: "ax_press")
        case .needsClick(let center):
            try checkScreenPoint(center)
            try EventPosting.click(at: center)
            return TargetCommandOutput(action: "press", method: "click")
        }
    }

    private func requirePoint(_ point: Point?) throws -> Point {
        guard let point else { throw MacUIError.internalFailure("The point check did not run for this action") }
        return point
    }
}
