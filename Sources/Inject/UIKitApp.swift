import AppKit
import ObjectiveC
import UICore
import XCDriverCore

/// A Mac Catalyst app's UIKit side. The harness is macOS code, so UIKit is asked by name.
@MainActor
enum UIKitApp {
    /// Whether this is the Mac Catalyst build of the harness, which `mac-run` loads into apps with iOS code only.
    #if CATALYST
    nonisolated static let isCurrentProcess = true
    #else
    nonisolated static let isCurrentProcess = false
    #endif

    /// The screen of an iPhone 17 Pro, in UIKit's points: the size of every scene of a light copy.
    private static let phoneSize = CGSize(width: 402, height: 874)
    private static let sizeWaitSeconds: TimeInterval = 5

    private static var scenes: [NSObject] {
        guard let application = NSClassFromString("UIApplication") as AnyObject?,
            let shared = Call.object(application, "sharedApplication"),
            let scenes = Call.object(shared, "connectedScenes") as? NSSet
        else { return [] }
        return scenes.allObjects.compactMap { $0 as? NSObject }
    }

    /// Holds a scene at the phone's size. Catalyst then resizes the window, a moment later.
    private static func givePhoneSize(to scene: NSObject) {
        guard let restrictions = Call.object(scene, "sizeRestrictions") as? NSObject else { return }
        for key in ["minimumSize", "maximumSize"] {
            restrictions.setValue(NSValue(size: phoneSize), forKey: key)
        }
    }

    /// Gives every scene the phone's size as it connects, one that the app opens later too.
    static func givePhoneSizeToNewScenes() {
        NotificationCenter.default.addObserver(
            forName: NSNotification.Name("UISceneWillConnectNotification"), object: nil, queue: .main
        ) { notification in
            MainActor.assumeIsolated {
                if let scene = notification.object as? NSObject { givePhoneSize(to: scene) }
            }
        }
    }

    /// Waits until every window of the app has the phone's size and its compact width. `done` gets what is wrong when
    /// that is not reached, and nil at once in a copy that is not a Mac Catalyst app.
    static func waitForPhoneSize(_ done: @escaping @MainActor (String?) -> Void) {
        guard isCurrentProcess else { return done(nil) }
        let end = Date(timeIntervalSinceNow: sizeWaitSeconds)
        func poll() {
            scenes.forEach(givePhoneSize)
            let windows = sceneWindows
            // Catalyst shows 77 points of its window for 100 of UIKit's, in whole points: a side can be one over.
            let isPhoneSized = !windows.isEmpty && windows.allSatisfy { window in
                let size = bounds(of: window).size
                return abs(size.width - phoneSize.width) <= 1 && abs(size.height - phoneSize.height) <= 1
            }
            let isCompact = windows.allSatisfy { window in
                Call.value("traitCollection", window).flatMap { $0 as? NSObject }
                    .flatMap { Call.value("horizontalSizeClass", $0) as? Int } == 1
            }
            if isPhoneSized, isCompact {
                say("window \(Int(phoneSize.width))x\(Int(phoneSize.height)) points, compact width")
                return done(nil)
            }
            guard Date() < end else {
                let reached = windows.map { "\(bounds(of: $0).width)x\(bounds(of: $0).height)" }.joined(separator: ", ")
                return done(
                    "The light iPhone copy's window did not get the phone's size, \(Int(phoneSize.width))x"
                        + "\(Int(phoneSize.height)) points with a compact width: it has "
                        + "\(reached.isEmpty ? "no window" : reached)\(isCompact ? "" : ", not compact")")
            }
            Server.shared.after(0.05, poll)
        }
        poll()
    }

    /// The frame of the picture of a canvas with this frame.
    static func pictureFrame(of canvas: Frame) -> Frame {
        isCurrentProcess ? LightCopyLabel.pictureFrame(of: canvas) : canvas
    }

    /// The windows that the app's scenes list.
    static var sceneWindows: [NSObject] {
        scenes.flatMap { (Call.object($0, "windows") as? [NSObject]) ?? [] }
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
        return windows.filter { nsWindow(of: $0) === window }
    }

    /// Gives `text` to the text field of `window` that has the keyboard's focus; false when none of UIKit's has it.
    static func insert(_ text: String, in window: NSWindow?) -> Bool {
        guard let field = focusedField(in: window) else { return false }
        field.perform(NSSelectorFromString("insertText:"), with: text)
        return true
    }

    /// The keys a phone's keyboard does not have.
    private static let functionKeys: Set<String> = [
        "up", "down", "left", "right", "home", "end", "page-up", "page-down", "forward-delete",
    ]

    /// A key that the app gets as a posted event stays held in a Mac Catalyst app, and repeats. So the key `name`,
    /// which types `characters`, is given to the focused field of `window` as a phone's keyboard gives it, or refused.
    /// Returns false for Escape and for a shortcut with Command or Control, which are posted.
    static func takesKey(
        _ name: String, typing characters: String, _ modifiers: [Modifier], in window: NSWindow?
    ) throws -> Bool {
        guard !functionKeys.contains(name) else {
            throw makeRefusal("a phone's keyboard has no arrow or page keys, and here one would stay held and repeat")
        }
        if modifiers.contains(.cmd) || modifiers.contains(.control) { return false }
        guard !modifiers.contains(.option) else { throw makeRefusal("a phone has no Option key") }
        if name == "escape" { return false }
        guard !(name == "tab" && modifiers.contains(.shift)) else {
            throw makeRefusal("a phone's keyboard cannot go back to the previous field; click it")
        }
        guard let field = focusedField(in: window) else { throw makeNoFieldError() }
        if name == "delete" {
            field.perform(NSSelectorFromString("deleteBackward"))
        } else {
            field.perform(NSSelectorFromString("insertText:"), with: characters == "\r" ? "\n" : characters)
        }
        return true
    }

    static func checkHasFocusedField(in window: NSWindow?) throws {
        guard focusedField(in: window) != nil else { throw makeNoFieldError() }
    }

    static func makeNoFieldError() -> MacUIError {
        makeRefusal("no text field has the keyboard's focus; click one first")
    }

    private static func makeRefusal(_ reason: String) -> MacUIError {
        .invalidInput("Not available in a light iPhone copy: \(reason)")
    }

    /// Refuses what has no meaning on a phone, or does not work in a Mac Catalyst app.
    static func checkWorks(_ command: DriverCommand) throws {
        switch command {
        // A mouse drag over text starts a tracking loop that waits for events which never come.
        case .drag: throw makeRefusal("a drag would hang it")
        case .hover: throw makeRefusal("a phone has no pointer to hover with")
        case .audit: throw makeRefusal("the audit reads AppKit's elements, and this app has UIKit's")
        case .macui(let arguments) where arguments.first == "resize": throw makeRefusal("a phone's screen has one size")
        default: return
        }
    }

    /// The window class of Catalyst has ordering, zoom and full screen methods of its own: blocks that are put on the
    /// classes loaded at the time must find it.
    static func checkWindowClassIsLoaded() {
        guard isCurrentProcess, NSClassFromString("UINSWindow") == nil else { return }
        say("FATAL UINSWindow is not loaded, so it cannot be blocked")
        _exit(94)
    }

    /// UIKit must read the copy's own clipboard, never the writer's. Told by the types alone: a type of our own is
    /// put on the private board, and UIKit's general board must name it.
    static func checkClipboardIsPrivate() {
        let type = "com.mac-node.harness-check"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("", forType: NSPasteboard.PasteboardType(type))
        let board = (NSClassFromString("UIPasteboard") as AnyObject?).flatMap { Call.object($0, "generalPasteboard") }
        let types = board.flatMap { Call.value("pasteboardTypes", $0) as? [String] } ?? []
        NSPasteboard.general.clearContents()
        guard types.contains(type) else {
            say("FATAL UIKit's clipboard is not the copy's own")
            _exit(94)
        }
        say("UIKit's clipboard is the copy's own")
    }

    /// A window of a subclass, unknown by name, of the app window's own class, or nil when that class is AppKit's own.
    /// A Mac Catalyst app's windows have ordering methods of their own, which the block must hold for.
    static func makeUnknownRelative(of window: NSWindow?, make: (NSWindow.Type) -> NSWindow) -> NSWindow? {
        guard isCurrentProcess, let window else { return nil }
        let cls: AnyClass = type(of: window)
        guard cls != NSWindow.self, cls != NSPanel.self, let pair = objc_allocateClassPair(cls, "UnknownProofRelative", 0)
        else { return nil }
        objc_registerClassPair(pair)
        return (pair as? NSWindow.Type).map(make)
    }

    private static func focusedField(in window: NSWindow?) -> NSObject? {
        guard let window else { return nil }
        func find(in view: NSObject) -> NSObject? {
            if view.responds(to: NSSelectorFromString("insertText:")),
                Call.value("isFirstResponder", view) as? Bool == true { return view }
            return (Call.value("subviews", view) as? [NSObject] ?? []).lazy.compactMap(find).first
        }
        return windows(in: window).lazy.compactMap(find).first
    }

    static func bounds(of view: NSObject) -> CGRect {
        (Call.value("bounds", view) as? NSValue)?.rectValue ?? .zero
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
