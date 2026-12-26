import Testing

@testable import XCDriverCore

struct OpenDatabaseTests {
    @Test func refusesACopyThatHoldsNoDatabaseOpen() {
        #expect(OpenDatabase.findProblem([])?.contains("no database") == true)
    }

    @Test func refusesADatabaseOutsideTheTemporaryFolderAndNamesIt() {
        let databases = [
            OpenDatabase(path: "/c/tmp/a.sqlite", isTemporary: true),
            OpenDatabase(path: "/c/Library/b.sqlite", isTemporary: false),
        ]

        #expect(OpenDatabase.findProblem(databases)?.hasSuffix("/c/Library/b.sqlite") == true)
    }

    @Test func acceptsDatabasesThatAreAllTemporary() {
        #expect(OpenDatabase.findProblem([OpenDatabase(path: "/c/tmp/a.sqlite", isTemporary: true)]) == nil)
    }
}
