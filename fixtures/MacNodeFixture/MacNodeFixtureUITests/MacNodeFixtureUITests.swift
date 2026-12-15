import XCTest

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
