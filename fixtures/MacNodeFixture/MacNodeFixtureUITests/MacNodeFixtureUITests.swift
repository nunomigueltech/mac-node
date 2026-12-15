import XCTest
#if os(macOS)
import AppKit
#endif

final class MacNodeFixtureUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testIncrementUpdatesLabel() {
        let app = XCUIApplication()
        app.launch()

        app.buttons["incrementButton"].tap()

        XCTAssertEqual(displayedText(of: app.staticTexts["countLabel"]), "Count: 1")
    }

    @MainActor
    func testAccessibilityAudit() throws {
        let app = XCUIApplication()
        app.launch()

        try app.performAccessibilityAudit()
    }

    #if os(macOS)
    @MainActor
    func testDropFileFromFinder() throws {
        let fileName = "drop-\(UUID().uuidString).txt"
        let folderURL = FileManager.default.temporaryDirectory.appending(path: "MacNodeFixtureDrop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        try Data("dropped by a UI test".utf8).write(to: folderURL.appending(path: fileName))
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        defer {
            if finder.windows.firstMatch.exists {
                finder.typeKey("w", modifierFlags: .command)
            }
            try? FileManager.default.removeItem(at: folderURL)
        }
        let app = XCUIApplication()
        app.launch()

        NSWorkspace.shared.open(folderURL)
        let fileElement = finder.windows.firstMatch.descendants(matching: .any)[fileName].firstMatch
        XCTAssertTrue(fileElement.waitForExistence(timeout: 15), "Finder shows no element named \(fileName)")
        app.activate()
        let dropTarget = app.descendants(matching: .any)["dropTarget"].firstMatch
        XCTAssertTrue(dropTarget.waitForExistence(timeout: 5))
        fileElement.press(forDuration: 0.5, thenDragTo: dropTarget)

        XCTAssertEqual(displayedText(of: app.staticTexts["dropLabel"]), "Dropped: \(fileName)")
    }
    #endif

    /// macOS exposes a SwiftUI `Text`'s string as the element's value and leaves its label empty; iOS uses the label.
    @MainActor
    private func displayedText(of element: XCUIElement) -> String? {
        #if os(macOS)
        return element.value as? String
        #else
        return element.label
        #endif
    }

    @MainActor
    func testLaunchPerformance() {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
