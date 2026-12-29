import AppKit
import ObjectiveC

/// A Mac Catalyst app's UIKit side. The harness is macOS code, so UIKit is asked by name.
@MainActor
enum UIKitApp {
    /// Only an app built from iOS code names the device families it runs on.
    nonisolated static let isCurrentProcess = Bundle.main.object(forInfoDictionaryKey: "UIDeviceFamily") != nil

    /// The windows that the app's scenes list.
    static var sceneWindows: [NSObject] {
        guard let application = NSClassFromString("UIApplication") as AnyObject?,
            let shared = Call.object(application, "sharedApplication"),
            let scenes = Call.object(shared, "connectedScenes") as? NSSet
        else { return [] }
        return scenes.allObjects.compactMap { $0 as? NSObject }
            .flatMap { (Call.object($0, "windows") as? [NSObject]) ?? [] }
    }

    /// Those and the windows of presented screens: under Catalyst a sheet is in a window that no scene lists.
    static var windows: [NSObject] {
        var found = sceneWindows
        var index = 0
        while index < found.count {
            var controller = Call.object(found[index], "rootViewController")
            while let presented = controller.flatMap({ Call.object($0, "presentedViewController") }) {
                if let window = Call.object(presented, "viewIfLoaded").flatMap({ Call.object($0, "window") }),
                    !found.contains(window)
                {
                    found.append(window)
                }
                controller = presented
            }
            index += 1
        }
        return found
    }

    /// The window that shows `uiWindow`, as Catalyst's application delegate tells it.
    static func nsWindow(of uiWindow: NSObject) -> NSWindow? {
        let selector = NSSelectorFromString("hostWindowForUIWindow:")
        guard let delegate = NSApp.delegate as? NSObject, delegate.responds(to: selector),
            let host = delegate.perform(selector, with: uiWindow)?.takeUnretainedValue()
        else { return nil }
        return Call.object(host, "attachedWindow") as? NSWindow
    }

    /// The UIKit windows that `window` shows.
    static func windows(in window: NSWindow) -> [NSObject] {
        guard isCurrentProcess else { return [] }
        let all = windows
        let hosted = all.filter { nsWindow(of: $0) === window }
        if !hosted.isEmpty { return hosted }
        let listed = sceneWindows
        if window.sheetParent != nil { return all.filter { !listed.contains($0) } }
        return catalystWindowClasses.contains(NSStringFromClass(type(of: window))) ? listed : []
    }

    /// Gives `text` to the text field of `window` that has the keyboard's focus; false when none of UIKit's has it.
    static func insert(_ text: String, in window: NSWindow) -> Bool {
        guard let field = focusedField(in: window) else { return false }
        field.perform(NSSelectorFromString("insertText:"), with: text)
        return true
    }

    /// Does what a phone's keyboard does for the key `name`, which types `characters`, in the focused field of
    /// `window`; false when there is no such field or the keyboard has no such key.
    static func press(_ name: String, typing characters: String, in window: NSWindow) -> Bool {
        if name == "delete" {
            guard let field = focusedField(in: window) else { return false }
            field.perform(NSSelectorFromString("deleteBackward"))
            return true
        }
        let text = characters == "\r" ? "\n" : characters
        let isTyped = text == "\n" || text == "\t" || text.count == 1 && text.unicodeScalars.allSatisfy { $0.value >= 32 }
        return isTyped && insert(text, in: window)
    }

    private static func focusedField(in window: NSWindow) -> NSObject? {
        func find(in view: NSObject) -> NSObject? {
            if view.responds(to: NSSelectorFromString("insertText:")),
                view.value(forKey: "isFirstResponder") as? Bool == true { return view }
            return (Call.object(view, "subviews") as? [NSObject] ?? []).lazy.compactMap(find).first
        }
        return windows(in: window).lazy.compactMap(find).first
    }

    static func bounds(of view: NSObject) -> CGRect {
        guard view.responds(to: NSSelectorFromString("bounds")) else { return .zero }
        return (view.value(forKey: "bounds") as? NSValue)?.rectValue ?? .zero
    }

    /// Draws the UIKit windows that `window` hosts into `frame` of the current context, bottom left origin. Returns
    /// false when there are none or UIKit cannot be asked.
    static func draw(_ window: NSWindow, in frame: NSRect) -> Bool {
        let drawn = windows(in: window)
        let selector = NSSelectorFromString("drawViewHierarchyInRect:afterScreenUpdates:")
        let symbols = UnsafeMutableRawPointer(bitPattern: -2)
        guard !drawn.isEmpty, let context = NSGraphicsContext.current?.cgContext,
            let push = dlsym(symbols, "UIGraphicsPushContext"), let pop = dlsym(symbols, "UIGraphicsPopContext")
        else { return false }
        typealias Push = @convention(c) (CGContext) -> Void
        typealias Pop = @convention(c) () -> Void
        typealias Draw = @convention(c) (AnyObject, Selector, CGRect, Bool) -> Bool
        var succeeded = false
        for view in drawn {
            let bounds = bounds(of: view)
            guard view.responds(to: selector), bounds.width > 0, bounds.height > 0 else { continue }
            context.saveGState()
            // UIKit draws from the top left.
            context.translateBy(x: frame.minX, y: frame.maxY)
            context.scaleBy(x: frame.width / bounds.width, y: -frame.height / bounds.height)
            unsafeBitCast(push, to: Push.self)(context)
            if unsafeBitCast(view.method(for: selector), to: Draw.self)(view, selector, bounds, true) { succeeded = true }
            unsafeBitCast(pop, to: Pop.self)()
            context.restoreGState()
        }
        return succeeded
    }
}
