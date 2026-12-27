import Testing
import UICore
@testable import XCDriverCore

struct FiniteFrameTests {
    @Test func emptiesAFrameThatIsNotFinite() {
        #expect(Frame.ofFinite(x: .infinity, y: 1, width: 2, height: 3) == Frame(x: 0, y: 0, width: 0, height: 0))
        #expect(Frame.ofFinite(x: 1, y: 2, width: .nan, height: 3) == Frame(x: 0, y: 0, width: 0, height: 0))
        #expect(Frame.ofFinite(x: 1, y: 2, width: 3, height: 4) == Frame(x: 1, y: 2, width: 3, height: 4))
    }
}
