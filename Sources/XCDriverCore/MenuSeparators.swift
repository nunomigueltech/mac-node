/// Which separators a menu shows, as AppKit decides it once hidden items are gone.
public enum MenuSeparators {
    /// `items` without a separator at the start, at the end or right after another one.
    public static func tidy<Item>(_ items: [Item], isSeparator: (Item) -> Bool) -> [Item] {
        var kept: [Item] = []
        for item in items where !isSeparator(item) || kept.last.map(isSeparator) == false {
            kept.append(item)
        }
        if kept.last.map(isSeparator) == true { kept.removeLast() }
        return kept
    }
}
