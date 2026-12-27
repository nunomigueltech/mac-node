/// What the arrow keys do to the highlight of an open menu, as in an AppKit menu: up and down move over the items
/// that can be chosen and stop at the ends, right enters the highlighted item's submenu and left leaves it.
public enum MenuArrows {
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
                : items.last { $0 < path.last ?? Int.max }
            return next.map { parent + [$0] } ?? path
        case "right":
            guard !path.isEmpty, let first = choosableItems(path).first else { return path }
            return path + [first]
        case "left":
            return path.count > 1 ? path.dropLast() : path
        default:
            return path
        }
    }
}
