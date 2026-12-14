import Testing
import XCTest
@testable import FixtureKit

final class GreetingXCTests: XCTestCase {
    func testGreetingIncludesName() {
        XCTAssertEqual(greeting(for: "Ada"), "Hello, Ada!")
    }

    func testGreetingPerformance() {
        measure {
            _ = greeting(for: "Ada")
        }
    }
}

@Test func greetingIncludesNameInSwiftTesting() {
    #expect(greeting(for: "Grace") == "Hello, Grace!")
}
