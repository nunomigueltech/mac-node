import AppKit
import UICore

/// The picture of every window of the app, put together inside this process.
@MainActor
enum Picture {
    private static let scale: CGFloat = 2
    private static let cornerRadius: CGFloat = 10

    static var windows: [NSWindow] {
        NSApp.windows.filter { $0.isVisible && $0.frame.width > 1 && !Elements.isToolTip($0) }
            .sorted { VirtualMouse.rank($0) < VirtualMouse.rank($1) }
    }

    /// Where each window that the picture shows lies, by its number.
    static var windowFrames: [Int: NSRect] {
        Dictionary(windows.map { ($0.windowNumber, $0.frame) }, uniquingKeysWith: { first, _ in first })
    }

    /// What the picture shows, in screen coordinates: the union of every visible window. Clicks and the tree
    /// are relative to its top left corner.
    static var canvas: NSRect {
        let frames = windows.map(\.frame)
        guard let first = frames.first else { return .zero }
        return frames.dropFirst().reduce(first) { $0.union($1) }
    }

    static func png() -> Data? {
        image().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
    }

    static func image() -> CGImage? {
        flushViews()
        let canvas = self.canvas
        // In the pixel format of the windows' pictures: to draw them into any other, Core Graphics converts each one
        // and keeps both in a cache that grows until the memory guard ends the copy.
        guard canvas.width > 0,
            let bitmap = Renderer.bitmap(
                width: Int((canvas.width * scale).rounded()), height: Int((canvas.height * scale).rounded()))
        else { return nil }
        let context = NSGraphicsContext(cgContext: bitmap, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        NSAffineTransform(transform: AffineTransform(scale: scale)).concat()
        NSColor(white: 0.5, alpha: 1).setFill()
        NSRect(origin: .zero, size: canvas.size).fill()
        for window in windows { draw(window, at: window.frame.offsetBy(dx: -canvas.minX, dy: -canvas.minY)) }
        if capturedMenu != nil { drawOpenMenus(in: canvas.size) }
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.makeImage()
    }

    /// Core Animation's renderer draws the window; when it cannot, `cacheDisplay` draws the views.
    private static func draw(_ window: NSWindow, at frame: NSRect) {
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(roundedRect: frame, xRadius: cornerRadius, yRadius: cornerRadius).fill()
        }
        if let image = Renderer.picture(of: window, scale: scale) {
            NSGraphicsContext.current?.cgContext.draw(image, in: frame)
        } else if let view = window.contentView?.superview ?? window.contentView,
            let cached = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        {
            view.cacheDisplay(in: view.bounds, to: cached)
            cached.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        }
        NSColor(white: 0.55, alpha: 0.7).setStroke()
        NSBezierPath(roundedRect: frame, xRadius: cornerRadius, yRadius: cornerRadius).stroke()
    }

    private static let menuRowHeight: CGFloat = 20
    private static let menuWidth: CGFloat = 250

    /// A stand-in for a menu that was never put on screen: the open menu, which says so in its first row, and beside
    /// it each open submenu at the height of the item it belongs to.
    private static func drawOpenMenus(in size: NSSize) {
        let anchor = openMenuAnchor.map { NSPoint(x: $0.x - canvas.minX, y: $0.y - canvas.minY) }
            ?? NSPoint(x: 40, y: size.height - 40)
        var box = NSRect.zero
        var opener = 0
        for (level, menu) in openMenuChain().enumerated() {
            let highlighted = highlightedMenuPath.indices.contains(level) && menu.items.indices.contains(highlightedMenuPath[level])
                ? menu.items[highlightedMenuPath[level]] : nil
            var rows = level == 0 ? ["(menu, drawn by the harness)"] : []
            var highlightedRow = 0
            for item in menu.items where !item.isHidden {
                if item === highlighted { highlightedRow = rows.count }
                rows.append(row(for: item, isHighlighted: item === highlighted))
            }
            let height = CGFloat(rows.count) * menuRowHeight + 10
            var origin = NSPoint(x: min(anchor.x, size.width - menuWidth - 10), y: anchor.y - height)
            if level > 0 {
                // To the right of its parent; where the picture ends there, below the parent's highlighted row, which
                // must stay readable.
                let fits = box.maxX + menuWidth <= size.width
                origin.x = fits ? box.maxX : min(box.minX + 40, size.width - menuWidth)
                origin.y = box.maxY - CGFloat(opener + (fits ? 0 : 1)) * menuRowHeight - height - (fits ? 0 : 6)
            }
            box = NSRect(x: max(0, origin.x), y: max(0, origin.y), width: menuWidth, height: height)
            opener = highlightedRow
            draw(rows, in: box)
        }
    }

    private static func row(for item: NSMenuItem, isHighlighted: Bool) -> String {
        if item.isSeparatorItem { return "  ────" }
        return (isHighlighted ? "▶ " : "") + (item.state == .on ? "✓ " : "  ") + item.title
            + (item.submenu != nil ? " ▸" : "") + (item.isEnabled ? "" : " (disabled)")
    }

    private static func draw(_ rows: [String], in box: NSRect) {
        NSColor(white: 0.97, alpha: 1).setFill()
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
        NSColor.gray.setStroke()
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).stroke()
        for (index, row) in rows.enumerated() {
            (row as NSString).draw(
                at: NSPoint(x: box.minX + 10, y: box.maxY - 25 - CGFloat(index) * menuRowHeight),
                withAttributes: [.font: NSFont.menuFont(ofSize: 13), .foregroundColor: NSColor.black])
        }
    }
}
