import Foundation

public enum ScrollDirection: String, CaseIterable, Sendable {
    case up, down, left, right
}

public struct LaunchRequest: Equatable, Sendable {
    public let appPath: String
    public let homePath: String
    public let outputLogPath: String
    public let arguments: [String]
}

/// What macui verifies before acting. A command runs its checks in the order of `TargetAction.requiredChecks`.
public enum TargetCheck: Equatable, Sendable {
    case identity
    case pointOnTargetWindow
    case accessibilityPermission
    case elementAtPointOnTarget
    case screenRecordingPermission
}

public enum TargetAction: Equatable, Sendable {
    case terminate
    case capture(outputPath: String)
    case tree(maxDepth: Int)
    case press(ElementQuery)
    case click(windowPoint: Point)
    case type(textFilePath: String)
    case key(Key, modifiers: [Modifier])
    case scroll(direction: ScrollDirection, amount: Int, windowPoint: Point?)
    case menu(items: [String])
    case resize(width: Int, height: Int)

    /// Identity first, then refusals that need no permission, then permissions, then the refusals that
    /// need Accessibility, so a refusal is observable on a machine that granted nothing.
    public var requiredChecks: [TargetCheck] {
        switch self {
        case .terminate: [.identity]
        case .capture: [.identity, .screenRecordingPermission]
        case .click, .scroll: [.identity, .pointOnTargetWindow, .accessibilityPermission, .elementAtPointOnTarget]
        case .tree, .press, .type, .key, .menu, .resize: [.identity, .accessibilityPermission]
        }
    }
}

public enum MacUICommand: Equatable, Sendable {
    case help(String)
    case version
    case permissions(prompt: Bool)
    case launch(LaunchRequest)
    case targetBound(ExpectedTarget, TargetAction)
}

public enum MacUIVersion {
    public static let current = "0.5.0"
}
