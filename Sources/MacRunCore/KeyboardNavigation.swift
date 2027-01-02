import XCDriverCore

/// What the `keyboard_navigation` option says to agents.
extension KeyboardNavigation {
    static let optionName = "keyboard_navigation"

    static let liveOnlyMessage =
        "\(optionName) works only in a live Mac app. On the desktop and the simulator a setting of the whole machine "
        + "decides it, and mac-node does not change that. Use target live with a macos build (Carrel Writer only)."

    static let lightCopyMessage =
        "\(optionName) is not available in a light iPhone copy, which has no Tab traversal. Use target live with a "
        + "macos build of the app."

    static func describeFailure(_ problem: Problem, on macOS: MacOSRelease) -> String {
        "Keyboard navigation could not be turned on in this live app: \(problem.rawValue). The likely cause is a macOS "
            + "change (this Mac runs macOS \(macOS)), so what Tab does without it is not a fault of the app. Start "
            + "without \(optionName) for other work, tell the owner, and see \(ProofRecords.partsDocument)"
    }
}
