import Testing

@testable import UICore

@Test func splitsTextIntoChunksOfTheUnitLimit() {
    #expect(TextChunking.chunks(of: "abcdefg", maxUTF16Units: 3) == ["abc", "def", "g"])
}

@Test func neverSplitsASurrogatePair() {
    #expect(TextChunking.chunks(of: "ab😀cd", maxUTF16Units: 3) == ["ab", "😀c", "d"])
}

@Test func returnsNoChunksForEmptyText() {
    #expect(TextChunking.chunks(of: "", maxUTF16Units: 20).isEmpty)
}
