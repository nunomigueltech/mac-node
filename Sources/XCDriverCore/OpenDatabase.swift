/// A database file that a live app holds open.
public struct OpenDatabase: Sendable {
    public let path: String
    /// Under the app's own temporary folder, where only a test's data is.
    public let isTemporary: Bool

    public init(path: String, isTemporary: Bool) {
        self.path = path
        self.isTemporary = isTemporary
    }

    /// Why a copy with these databases open is refused, or nil when every one of them is shown to be a test's. A
    /// copy with none is refused: where it keeps its data is then not known.
    public static func findProblem(_ databases: [OpenDatabase]) -> String? {
        if databases.isEmpty { return "The app opened no database, so where it keeps its data is not known" }
        return databases.first { !$0.isTemporary }
            .map { "The app opened a database outside its temporary folder: \($0.path)" }
    }
}
