/// Raw values are the wire format shared by the job JSON and the command line.

public enum JobAction: String, Codable, Sendable, CaseIterable {
    case build
    case test
}

public enum Platform: String, Codable, Sendable, CaseIterable {
    case macos
    case iosSimulator = "ios-sim"
}

public enum TestKind: String, Codable, Sendable, CaseIterable {
    case package
    case unit
    case ui
    case hiddenUI = "hidden-ui"
    case all
}

extension TestKind {
    /// `all` runs unit and UI tests in one xcodebuild invocation, so its time limit covers both.
    var includesUITests: Bool { self == .ui || self == .all }
}

public enum ClientKind: String, Codable, Sendable, CaseIterable {
    case agent
    case ci
}
