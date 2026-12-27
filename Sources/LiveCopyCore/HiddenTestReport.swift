import Foundation

/// What the test layer says about the one test its process ran; `mac-run` reads it when the process has ended.
public struct HiddenTestReport: Codable, Equatable, Sendable {
    public static let fileName = "report.json"
    /// The last picture of the copy, beside the report.
    public static let pictureFileName = "picture.png"

    public enum Outcome: String, Codable, Sendable {
        case passed, failed, skipped
    }

    public struct Failure: Codable, Equatable, Sendable {
        public var message: String
        public var file: String?
        public var line: Int?

        public init(message: String, file: String? = nil, line: Int? = nil) {
            self.message = message
            self.file = file
            self.line = line
        }
    }

    /// What a failure says when a hidden copy cannot stand in for the desktop.
    public static let useKindUI = "Run this test with kind ui."

    private static let unsupported = "Not supported in a hidden copy"

    public static func describeUnsupported(_ what: String) -> String {
        "\(unsupported): \(what). \(useKindUI)"
    }

    /// Rewords what the harness says to the client of a live app, and adds that advice.
    public mutating func adviseKindUI() {
        for index in failures.indices {
            var message = failures[index].message
                .replacing(LiveCopyPipe.liveSessionExitedAdvice, with: "")
                .replacing("; end the session and start a new one", with: "")
                .replacing(". The app may show no further dialog: start a new session", with: "")
            if message.contains("live app") {
                message = message.replacing("live app", with: "hidden copy")
                    + ". \(Self.unsupported). \(Self.useKindUI)"
            }
            failures[index].message = message
        }
    }

    public var outcome: Outcome
    public var failures: [Failure]
    /// A window of the copy reached the screen, or the copy came to the front: no further test may start.
    public var wasCopyVisible: Bool

    public init(outcome: Outcome, failures: [Failure] = [], wasCopyVisible: Bool = false) {
        self.outcome = outcome
        self.failures = failures
        self.wasCopyVisible = wasCopyVisible
    }
}

/// The environment variables through which `mac-run` tells the test layer where its copy and its files are.
public enum HiddenTestEnvironment {
    /// The signed copy of the app that this process's slot starts.
    public static let app = "HIDDEN_UI_APP"
    public static let harness = "HIDDEN_UI_HARNESS"
    /// An empty folder on the internal disk for this test's files.
    public static let folder = "HIDDEN_UI_FOLDER"
    /// How long a copy may live, in seconds.
    public static let limitSeconds = "HIDDEN_UI_LIMIT"
    /// Set when copies must draw stand-ins for menus.
    public static let menuStandIns = "HIDDEN_UI_MENU_STAND_INS"
    /// The process id of the `mac-run` that started the test's process.
    public static let runnerProcessID = "HIDDEN_UI_RUNNER"
}
