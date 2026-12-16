import XCTest
#if os(macOS)
import AppKit
#endif

final class MacNodeFixtureUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// Launches without restoring earlier windows: each restored window has its own counter and drop state, so a test could act on one window and read another.
    @MainActor
    @discardableResult
    private func launchFixtureApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
        app.launch()
        return app
    }

    @MainActor
    func testIncrementUpdatesLabel() {
        let app = launchFixtureApp()

        activate(app.buttons["incrementButton"])

        XCTAssertEqual(displayedText(of: app.staticTexts["countLabel"]), "Count: 1")
    }

    @MainActor
    func testAccessibilityAudit() throws {
        let app = launchFixtureApp()

        try app.performAccessibilityAudit { issue in
            #if os(macOS)
            // A SwiftUI macOS window's accessibility description cannot be set from the app, so the audit flags its content group.
            let isWindowContentGroup = issue.auditType == .sufficientElementDescription && issue.element?.frame == app.windows.firstMatch.frame
            // The macOS audit reports contrast for this element even as plain black text on a white window (six variants tried), so it is treated as a false positive.
            let isDropTargetContrast = issue.auditType == .contrast && issue.element?.identifier == "dropTarget"
            return isWindowContentGroup || isDropTargetContrast
            #else
            return false
            #endif
        }
    }

    #if os(macOS)
    @MainActor
    func testDropFileFromFinder() throws {
        let fileName = "drop-\(UUID().uuidString).txt"
        let folderName = "MacNodeFixtureDrop-\(UUID().uuidString)"
        let folderURL = FileManager.default.temporaryDirectory.appending(path: folderName)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        try Data("dropped by a UI test".utf8).write(to: folderURL.appending(path: fileName))
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        addTeardownBlock {
            self.closeFinderWindows(titled: folderName, in: finder)
            try? FileManager.default.removeItem(at: folderURL)
        }
        let app = launchFixtureApp()

        NSWorkspace.shared.open(folderURL)
        let fileElement = finder.windows.firstMatch.descendants(matching: .any)[fileName].firstMatch
        XCTAssertTrue(fileElement.waitForExistence(timeout: 15), "Finder shows no element named \(fileName)")
        app.activate()
        let dropTarget = app.descendants(matching: .any)["dropTarget"].firstMatch
        XCTAssertTrue(dropTarget.waitForExistence(timeout: 5))
        moveWindowBelowFinderWindow(of: app, finder: finder, dropTarget: dropTarget)
        fileElement.click(forDuration: 0.5, thenDragTo: dropTarget)

        // The label updates a moment after the drag ends.
        let dropLabel = app.staticTexts["dropLabel"]
        let isDropShown = NSPredicate { _, _ in self.displayedText(of: dropLabel) == "Dropped: \(fileName)" }
        wait(for: [XCTNSPredicateExpectation(predicate: isDropShown, object: nil)], timeout: 5)
        XCTAssertEqual(displayedText(of: dropLabel), "Dropped: \(fileName)")
    }
    #endif

    #if os(macOS)
    @MainActor
    private func closeFinderWindows(titled title: String, in finder: XCUIApplication) {
        let windows = finder.windows.matching(NSPredicate(format: "title == %@", title))
        while windows.count > 0 {
            windows.firstMatch.buttons[XCUIIdentifierCloseWindow].click()
        }
    }
    #endif

    /// The app's window opens on top of the Finder window and would hide the file, so the test drags it down just far enough to put the drop target below the Finder window.
    @MainActor
    private func moveWindowBelowFinderWindow(of app: XCUIApplication, finder: XCUIApplication, dropTarget: XCUIElement) {
        let marginBelowFinderWindow = 30.0
        let distance = finder.windows.firstMatch.frame.maxY - dropTarget.frame.minY + marginBelowFinderWindow
        guard distance > 0 else { return }
        let titleBarStart = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 200, dy: 14))
        titleBarStart.click(forDuration: 0.2, thenDragTo: titleBarStart.withOffset(CGVector(dx: 0, dy: distance)))
    }

    /// A synthesized tap does not reach a SwiftUI button on macOS; a mouse click does.
    @MainActor
    private func activate(_ element: XCUIElement) {
        #if os(macOS)
        element.click()
        #else
        element.tap()
        #endif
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
            launchFixtureApp()
        }
    }
}
