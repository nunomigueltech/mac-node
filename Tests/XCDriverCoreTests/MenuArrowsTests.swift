import Testing
import XCDriverCore

struct MenuArrowsTests {
    /// A menu whose item 1 cannot be chosen and whose item 3 has a submenu of two items.
    private func path(after key: String, from path: [Int]) -> [Int] {
        MenuArrows.path(after: key, from: path) { parent in
            switch parent {
            case []: [0, 2, 3]
            case [3]: [0, 1]
            default: []
            }
        }
    }

    @Test func downAndUpStartAtTheEndsAndStopThere() {
        #expect(path(after: "down", from: []) == [0])
        #expect(path(after: "up", from: []) == [3])
        #expect(path(after: "down", from: [3]) == [3])
        #expect(path(after: "up", from: [0]) == [0])
    }

    @Test func downSkipsAnItemThatCannotBeChosen() {
        #expect(path(after: "down", from: [0]) == [2])
    }

    @Test func rightEntersASubmenuAndLeftLeavesIt() {
        #expect(path(after: "right", from: [3]) == [3, 0])
        #expect(path(after: "down", from: [3, 0]) == [3, 1])
        #expect(path(after: "left", from: [3, 1]) == [3])
    }

    @Test func rightAndLeftDoNothingWithoutASubmenu() {
        #expect(path(after: "right", from: [2]) == [2])
        #expect(path(after: "right", from: []) == [])
        #expect(path(after: "left", from: [2]) == [2])
    }

    @Test func inASubmenuWithNothingHighlightedDownAndUpStartAtItsEnds() {
        #expect(path(after: "down", from: [3, MenuArrows.noItem]) == [3, 0])
        #expect(path(after: "up", from: [3, MenuArrows.noItem]) == [3, 1])
        #expect(path(after: "right", from: [3, MenuArrows.noItem]) == [3, MenuArrows.noItem])
        #expect(path(after: "left", from: [3, MenuArrows.noItem]) == [3])
    }

    @Test func aSectionHeaderIsNeverHighlighted() {
        #expect(!MenuArrows.canHighlight(isEnabled: true, isHidden: false, isSeparator: false, isSectionHeader: true, isFoldedAway: false))
        #expect(MenuArrows.canHighlight(isEnabled: true, isHidden: false, isSeparator: false, isSectionHeader: false, isFoldedAway: false))
        #expect(!MenuArrows.canHighlight(isEnabled: false, isHidden: false, isSeparator: false, isSectionHeader: false, isFoldedAway: false))
    }

    @Test func anAlternateFoldsIntoTheItemAboveItOnly() {
        #expect(MenuArrows.foldsAway(key: "w", modifiers: 2, above: "w", modifiers: 1))
        #expect(!MenuArrows.foldsAway(key: "w", modifiers: 1, above: "w", modifiers: 1))
        #expect(!MenuArrows.foldsAway(key: "q", modifiers: 2, above: "w", modifiers: 1))
        #expect(!MenuArrows.canHighlight(
            isEnabled: true, isHidden: false, isSeparator: false, isSectionHeader: false, isFoldedAway: true))
    }
}
