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

    /// What the picture shows, in screen coordinates: the union of every visible window. Clicks and the tree
    /// are relative to its top left corner.
    static var canvas: NSRect {
        let frames = windows.map(\.frame)
        guard let first = frames.first else { return .zero }
        return frames.dropFirst().reduce(first) { $0.union($1) }
    }

    static func png() -> Data? {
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
        if let menu = capturedMenu { draw(menu, in: canvas.size) }
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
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

    /// A stand-in for a menu that was never put on screen. It says so in its first row.
    private static func draw(_ menu: NSMenu, in size: NSSize) {
        var rows = ["(menu, drawn by the harness)"]
        // The submenu that the arrow keys are in is drawn in place of its parents.
        var menu = menu
        for index in highlightedMenuPath.dropLast() { menu = menu.items[index].submenu ?? menu }
        let highlighted = highlightedMenuPath.last.map { menu.items[$0] }
        for item in menu.items where !item.isHidden {
            if item.isSeparatorItem { rows.append("  ────"); continue }
            rows.append((item === highlighted ? "▶ " : "") + (item.state == .on ? "✓ " : "  ") + item.title + (item.submenu != nil ? " ▸" : "") + (item.isEnabled ? "" : " (disabled)"))
        }
        let height = CGFloat(rows.count) * 20 + 10
        let anchor = Commands.lastPoint.map { NSPoint(x: $0.x - canvas.minX, y: $0.y - canvas.minY) } ?? NSPoint(x: 40, y: size.height - 40)
        let box = NSRect(x: min(anchor.x, size.width - 260), y: max(0, anchor.y - height), width: 250, height: height)
        NSColor(white: 0.97, alpha: 1).setFill()
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
        NSColor.gray.setStroke()
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).stroke()
        for (index, row) in rows.enumerated() {
            (row as NSString).draw(
                at: NSPoint(x: box.minX + 10, y: box.maxY - 25 - CGFloat(index) * 20),
                withAttributes: [.font: NSFont.menuFont(ofSize: 13), .foregroundColor: NSColor.black])
        }
    }
}
