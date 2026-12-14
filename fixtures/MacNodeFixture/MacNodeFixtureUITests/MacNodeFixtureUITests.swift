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

        XCTAssertEqual(app.staticTexts["countLabel"].label, "Count: 1")
    }

    @MainActor
    func testLaunchPerformance() {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
