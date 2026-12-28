/// What the arrow keys do to the highlight of an open menu, as in an AppKit menu: up and down move over the items
/// that can be chosen and stop at the ends, right enters the highlighted item's submenu and left leaves it.
public enum MenuArrows {
    /// The last index of a path to an open submenu in which nothing is highlighted yet.
    public static let noItem = -1

    /// Whether the highlight can rest on an item. A section's header is only a title.
    public static func canHighlight(
        isEnabled: Bool, isHidden: Bool, isSeparator: Bool, isSectionHeader: Bool, isFoldedAway: Bool
    ) -> Bool {
        isEnabled && !isHidden && !isSeparator && !isSectionHeader && !isFoldedAway
    }

    /// Whether AppKit folds an alternate item into the one above it: their key equivalent is the same, their
    /// modifier keys differ.
    public static func foldsAway(key: String, modifiers: UInt, above: String, modifiers aboveModifiers: UInt) -> Bool {
        key == above && modifiers != aboveModifiers
    }

    /// `path` is the highlighted item's index, after those of the items whose submenus lead to it; empty while
    /// nothing is highlighted. `choosableItems` gives the indices that can be highlighted in the submenu that a path
    /// leads to, none where it leads to no submenu.
    public static func path(after key: String, from path: [Int], choosableItems: ([Int]) -> [Int]) -> [Int] {
        switch key {
        case "up", "down":
            let parent = Array(path.dropLast())
            let items = choosableItems(parent)
            let next = key == "down"
                ? items.first { $0 > path.last ?? -1 }
                : items.last { $0 < path.last.flatMap { $0 == noItem ? nil : $0 } ?? Int.max }
            return next.map { parent + [$0] } ?? path
        case "right":
            guard !path.isEmpty, path.last != noItem, let first = choosableItems(path).first else { return path }
            return path + [first]
        case "left":
            return path.count > 1 ? path.dropLast() : path
        default:
            return path
        }
    }
}
