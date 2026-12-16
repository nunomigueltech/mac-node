import XCTest
@testable import MacNodeFixture

final class CounterTests: XCTestCase {
    func testStartsAtZero() {
        XCTAssertEqual(Counter().count, 0)
    }

    func testIncrementAddsOne() {
        var counter = Counter()

        counter.increment()

        XCTAssertEqual(counter.count, 1)
    }
}
