import AppKit
import UICore
import XCDriverCore

/// The picture of every window of the app, put together inside this process.
@MainActor
enum Picture {
    private static let scale: CGFloat = 2
    private static let cornerRadius: CGFloat = 10
    /// A Mac Catalyst app's picture gets a strip below it, so that nobody takes it for an iPhone's. Below, so that
    /// the points of clicks and of the tree stay the same.
    private static var labelHeight: CGFloat { UIKitApp.isCurrentProcess ? 24 : 0 }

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

    static func image(showsCursor: Bool = true) -> CGImage? {
        flushViews()
        let canvas = self.canvas
        // In the pixel format of the windows' pictures: to draw them into any other, Core Graphics converts each one
        // and keeps both in a cache that grows until the memory guard ends the copy.
        guard canvas.width > 0,
            let bitmap = Renderer.bitmap(
                width: Int((canvas.width * scale).rounded()), height: Int(((canvas.height + labelHeight) * scale).rounded()))
        else { return nil }
        let context = NSGraphicsContext(cgContext: bitmap, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        NSAffineTransform(transform: AffineTransform(scale: scale)).concat()
        if labelHeight > 0 { drawLabel(width: canvas.width) }
        bitmap.translateBy(x: 0, y: labelHeight)
        NSColor(white: 0.5, alpha: 1).setFill()
        NSRect(origin: .zero, size: canvas.size).fill()
        for window in windows { draw(window, at: window.frame.offsetBy(dx: -canvas.minX, dy: -canvas.minY)) }
        if capturedMenu != nil {
            // Core Animation's renderer draws the text of a Mac Catalyst app's menus upside down.
            let problem = UIKitApp.isCurrentProcess ? "a Mac Catalyst app" : drawSystemMenus(into: bitmap, canvas: canvas)
            if let problem {
                say("menu drawn by the harness: \(problem)")
                menuAppearance.performAsCurrentDrawingAppearance { drawOpenMenus(in: canvas.size) }
            }
        }
        if showsCursor { Cursor.draw(on: canvas) }
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.makeImage()
    }

    private static func drawLabel(width: CGFloat) {
        let strip = NSRect(x: 0, y: 0, width: width, height: labelHeight)
        NSColor.black.setFill()
        strip.fill()
        ("Light copy, not an iPhone" as NSString).draw(
            at: NSPoint(x: 10, y: 4), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 13), .foregroundColor: NSColor.white])
    }

    /// Core Animation's renderer draws the window; when it cannot, `cacheDisplay` draws the views.
    private static func draw(_ window: NSWindow, at frame: NSRect) {
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(roundedRect: frame, xRadius: cornerRadius, yRadius: cornerRadius).fill()
        }
        // Core Animation's renderer leaves a Mac Catalyst window empty: UIKit draws its own.
        if UIKitApp.draw(window, in: frame) {
        } else if let image = Renderer.picture(of: window, scale: scale) {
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

    /// AppKit's own menu windows, moved as one where they would leave the picture. Returns why they are not drawn,
    /// or nil when they are.
    private static func drawSystemMenus(into bitmap: CGContext, canvas: NSRect) -> String? {
        let pointer = openMenuAnchor ?? NSPoint(x: canvas.minX + 40, y: canvas.maxY - 40)
        return RealMenu.present(
            openMenuChain(), path: highlightedMenuPath, placement: openMenuPlacement, pointer: pointer,
            appearance: menuAppearance
        ) { windows, popups, highlightedRow in
            let box = popups.dropFirst().reduce(popups.first?.frame ?? .zero) { $0.union($1.frame) }
            let dx = max(canvas.minX, min(box.minX, canvas.maxX - box.width)) - box.minX
            // A menu taller than the picture shows its first rows, or as far down as it takes to show the highlighted one.
            var dy = min(canvas.maxY - box.height, max(box.minY, canvas.minY)) - box.minY
            if let row = highlightedRow {
                dy += max(0, canvas.minY - (row.minY + dy))
                dy -= max(0, row.maxY + dy - canvas.maxY)
            }
            for window in windows {
                let frame = window.frame.offsetBy(dx: dx - canvas.minX, dy: dy - canvas.minY)
                // Glass shows what lies behind it: the picture so far.
                let behind = bitmap.makeImage().map {
                    (image: $0, frame: CGRect(origin: CGPoint(x: -frame.minX, y: -frame.minY), size: canvas.size))
                }
                // The context is scaled to points already.
                if let image = Renderer.picture(of: window, scale: scale, behind: behind) { bitmap.draw(image, in: frame) }
            }
        }
    }

    private nonisolated static let menuRowHeight: CGFloat = 20
    private nonisolated static let menuSeparatorHeight: CGFloat = 9
    private static let menuWidth: CGFloat = 250
    private static let menuPadding: CGFloat = 5

    private enum MenuRow {
        case harnessNote
        case item(NSMenuItem)
        case separator

        var height: CGFloat {
            if case .separator = self { return Picture.menuSeparatorHeight }
            return Picture.menuRowHeight
        }

        func shows(_ item: NSMenuItem?) -> Bool {
            if case .item(let own) = self { return own === item }
            return false
        }
    }

    private static func totalHeight(of rows: some Sequence<MenuRow>) -> CGFloat {
        rows.reduce(0) { $0 + $1.height }
    }

    /// The window that the open menu belongs to, for the appearance it is drawn in.
    private static var menuAppearance: NSAppearance {
        let owner = openMenuAnchor.flatMap { anchor in windows.last { $0.frame.contains(anchor) } } ?? NSApp.keyWindow
        return owner?.effectiveAppearance ?? NSApp.effectiveAppearance
    }

    /// A stand-in for a menu that was never put on screen: the open menu, which says so in its first row, and beside
    /// it each open submenu at the height of the item it belongs to.
    private static func drawOpenMenus(in size: NSSize) {
        let anchor = openMenuAnchor.map { NSPoint(x: $0.x - canvas.minX, y: $0.y - canvas.minY) }
            ?? NSPoint(x: 40, y: size.height - 40)
        var box = NSRect.zero
        var openerTop: CGFloat = 0
        for (level, menu) in openMenuChain().enumerated() {
            let highlighted = highlightedMenuPath.indices.contains(level) && menu.items.indices.contains(highlightedMenuPath[level])
                ? menu.items[highlightedMenuPath[level]] : nil
            let rows = makeRows(of: menu, isOutermost: level == 0)
            let height = totalHeight(of: rows) + 2 * menuPadding
            var origin = NSPoint(x: min(anchor.x, size.width - menuWidth - 10), y: anchor.y - height)
            if level > 0 {
                // To the right of its parent; where the picture ends there, below the parent's highlighted row, which
                // must stay readable.
                let fits = box.maxX + menuWidth <= size.width
                origin.x = fits ? box.maxX : min(box.minX + 40, size.width - menuWidth)
                origin.y = box.maxY - openerTop - height - (fits ? 0 : menuRowHeight + menuPadding)
            }
            box = NSRect(x: max(0, origin.x), y: max(0, origin.y), width: menuWidth, height: height)
            openerTop = totalHeight(of: rows.prefix { !$0.shows(highlighted) })
            draw(rows, in: box, highlighting: highlighted)
        }
    }

    private static func makeRows(of menu: NSMenu, isOutermost: Bool) -> [MenuRow] {
        let shown = MenuSeparators.tidy(
            menu.items.filter { !$0.isHidden && !$0.isFoldedAway }, isSeparator: \.isSeparatorItem)
        let rows = shown.map { $0.isSeparatorItem ? MenuRow.separator : .item($0) }
        return (isOutermost ? [.harnessNote] : []) + rows
    }

    private static func draw(_ rows: [MenuRow], in box: NSRect, highlighting highlighted: NSMenuItem?) {
        let outline = NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8)
        NSColor.controlBackgroundColor.setFill()
        outline.fill()
        NSColor.separatorColor.setStroke()
        outline.stroke()
        var top = box.maxY - menuPadding
        for row in rows {
            let frame = NSRect(x: box.minX, y: top - row.height, width: box.width, height: row.height)
            switch row {
            case .harnessNote:
                drawText("(menu, drawn by the harness)", in: frame, color: .secondaryLabelColor)
            case .separator:
                NSColor.separatorColor.setFill()
                NSRect(x: frame.minX + 10, y: frame.midY, width: frame.width - 20, height: 1).fill()
            case .item(let item):
                draw(item, in: frame, isHighlighted: item === highlighted)
            }
            top -= row.height
        }
    }

    private static func draw(_ item: NSMenuItem, in frame: NSRect, isHighlighted: Bool) {
        if isHighlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: frame.insetBy(dx: 5, dy: 0), xRadius: 5, yRadius: 5).fill()
        }
        let title = (item.state == .on ? "✓ " : "    ") + item.title
            + (item.submenu != nil ? " ▸" : "") + (item.isEnabled ? "" : " (disabled)")
        let color: NSColor = isHighlighted ? .alternateSelectedControlTextColor
            : item.isEnabled ? .labelColor : .tertiaryLabelColor
        drawText(title, in: frame, color: color)
    }

    private static func drawText(_ text: String, in frame: NSRect, color: NSColor) {
        (text as NSString).draw(
            at: NSPoint(x: frame.minX + 10, y: frame.minY + 2),
            withAttributes: [.font: NSFont.menuFont(ofSize: 13), .foregroundColor: color])
    }
}
