import AppKit
import UICore
import XCDriverCore

// The harness's side of the live session's pipe, and what it asks of the app's windows and elements.

@MainActor
enum Harness {
    /// Runs the run loop and the app's own event queue, for the virtual mouse's glides and drags.
    static func pump(_ seconds: TimeInterval = 0.02) {
        let until = Date(timeIntervalSinceNow: seconds)
        repeat {
            if let event = NSApp.nextEvent(matching: .any, until: min(until, Date(timeIntervalSinceNow: 0.005)), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        } while Date() < until
    }
    /// The SQLite files this process holds open, and whether each is under its own temporary folder.
    static func openDatabases() -> [OpenDatabase] {
        func resolved(_ path: String) -> String {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            return realpath(path, &buffer) == nil ? path : String(cString: buffer)
        }
        let temporary = resolved(NSTemporaryDirectory()) + "/"
        var paths: Set<String> = []
        for descriptor in 0..<getdtablesize() {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &buffer) != -1 else { continue }
            let path = String(cString: buffer)
            let isDatabase = [".sqlite", ".store", ".db"].contains { path.hasSuffix($0) }
            if isDatabase { paths.insert(path) }
        }
        return paths.sorted().map { OpenDatabase(path: $0, isTemporary: $0.hasPrefix(temporary)) }
    }

    /// What this copy wrote under its own preferences suite goes with it. Callable off the main thread, which
    /// may hang while the copy has to end.
    nonisolated static func removeCleanStorePreferences() {
        UserDefaults.standard.removePersistentDomain(forName: "com.carrelwriter.clean-store-harness\(getpid())")
    }

    static func switchOnAccessibility() {
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
    }
}

@MainActor
func flushViews() {
    updateFullScreenTitleBars()
    for window in NSApp.windows where window.isVisible {
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }
    CATransaction.flush()
}

@MainActor
final class Server {
    static let shared = Server()
    /// Held for as long as the copy lives: App Nap comes back when the token is released.
    nonisolated(unsafe) private var activity: NSObjectProtocol?
    var popoverMoved = Date.distantPast

    func watchPopovers() {
        for name in [NSPopover.willShowNotification, NSPopover.didShowNotification, NSPopover.willCloseNotification, NSPopover.didCloseNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                MainActor.assumeIsolated { Server.shared.popoverMoved = Date() }
            }
        }
    }

    /// Reads one request line at a time from the pipe; the next one is read when this one is answered. The end of
    /// the pipe, which the session keeper holds open, ends the copy.
    nonisolated func start() {
        // Without this, App Nap stretches the timers of a background app, and typed text arrives very slowly.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "A live session drives this copy")
        Thread.detachNewThread {
            let done = DispatchSemaphore(value: 0)
            while let line = readLine() {
                if line.isEmpty { continue }
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                    MainActor.assumeIsolated { Commands.run(line) { done.signal() } }
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
                done.wait()
            }
            Harness.removeCleanStorePreferences()
            exit(0)
        }
    }

    /// An answer that cannot be encoded is answered with the reason, so that the copy stays.
    private func encodedReply(_ response: DriverResponse) throws -> Data {
        do {
            return try DriverJSON.encode(response)
        } catch {
            say("cannot encode a reply: \(error)")
            return try DriverJSON.encode(DriverResponse(
                id: response.id, exitCode: 70, message: "The app's answer could not be encoded: \(error)"))
        }
    }

    func reply(_ response: DriverResponse) {
        var data: Data
        do {
            data = try encodedReply(response)
        } catch {
            // The request still gets its answer, and the copy goes on.
            say("cannot encode a reply: \(error)")
            let failure = MacUIError.internalFailure("The app's answer cannot be encoded: \(error)")
            guard let encoded = try? DriverJSON.encode(DriverResponse(id: response.id, error: failure)) else { exit(94) }
            data = encoded
        }
        data.append(10)
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let n = write(replyFD, buffer.baseAddress! + offset, buffer.count - offset)
                if n <= 0 { exit(94) }
                offset += n
            }
        }
    }

    func after(_ seconds: Double, _ work: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: seconds, repeats: false) { _ in MainActor.assumeIsolated { work() } }
        RunLoop.main.add(timer, forMode: .common)
    }

    var visible: [NSWindow] { NSApp.windows.filter(\.isVisible) }

    var keyWindow: NSWindow? {
        if let window = NSApp.keyWindow, window.isVisible { return window }
        if let window = NSApp.mainWindow, window.isVisible { return window.attachedSheet ?? window }
        return visible.first { $0.styleMask.contains(.titled) && !($0 is NSPanel) }
    }

    /// What macOS sends an app when it is brought forward. Posted to the app's own queue; nothing leaves the process.
    func postActivation() {
        guard let event = NSEvent.otherEvent(
            with: .appKitDefined, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0, context: nil, subtype: NSEvent.EventSubtype.applicationActivated.rawValue, data1: 0, data2: 0)
        else { return }
        NSApp.postEvent(event, atStart: false)
    }

    /// The activation event is posted once the app has launched, so it behaves as the app in front.
    func watchActivationPoints() {
        NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { Server.shared.postActivation() }
        }
    }

    func frame(of object: NSObject) -> NSRect {
        guard object.responds(to: NSSelectorFromString("accessibilityFrame")) else { return .zero }
        return (object.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero
    }

    func post(_ event: NSEvent) { NSApp.postEvent(event, atStart: false) }

    /// Types a character of a text. It is written into its event, so a pending dead key does not change it: the
    /// app finishes the accent and then takes the character.
    func type(_ characters: String, code: UInt16) {
        makeKeyEvents(characters, code: code, modifiers: [], composesWithDeadKey: false).forEach(post)
    }

    /// The key's down and up events, or none when no window could get them. With `composesWithDeadKey`, a key
    /// pressed while a dead key's accent is pending composes with it.
    func makeKeyEvents(
        _ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags, composesWithDeadKey: Bool
    ) -> [NSEvent] {
        // A menu's shortcut works with no window open; other keys need one to go to.
        let isCommandChord = modifiers.contains(.command)
        let window = keyWindow
        // With option too the keyboard layout decides what the key gives: a symbol, or a dead key. The key after a
        // dead key composes with it only when its event is made the same way.
        let isFromLayout = isCommandChord || modifiers.contains(.option)
            || composesWithDeadKey && (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
        guard isCommandChord || window != nil else { return [] }
        return [NSEvent.EventType.keyDown, .keyUp].compactMap { type in
            isFromLayout
                ? layoutKeyEvent(isDown: type == .keyDown, code: code, modifiers: modifiers)
                : NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window?.windowNumber ?? 0, context: nil, characters: characters,
                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
        }
    }

    /// An event made from the key code gets its characters from the keyboard layout. A menu tells ⌘L from ⇧⌘L only
    /// by them: in an event made with the characters written in, ⌘L chooses the ⇧⌘L item. The same holds for what
    /// option gives.
    private func layoutKeyEvent(isDown: Bool, code: UInt16, modifiers: NSEvent.ModifierFlags) -> NSEvent? {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: isDown)
        // Without this the event carries the keys that are held on the desktop.
        event?.flags = CGEventFlags(rawValue: UInt64(modifiers.rawValue))
        return event.flatMap(NSEvent.init(cgEvent:))
    }

    func refresh(_ menu: NSMenu) {
        if let delegate = menu.delegate, delegate.menuNeedsUpdate?(menu) == nil { fillItemByItem(menu, from: delegate) }
        menu.update()
        addOnScreenMenuItems(to: menu)
    }

    /// The other way a delegate fills a menu that opens: it says how many items there are and sets up each of them.
    private func fillItemByItem(_ menu: NSMenu, from delegate: NSMenuDelegate) {
        guard let count = delegate.numberOfItems?(in: menu), count >= 0 else { return }
        while menu.numberOfItems > count { menu.removeItem(at: menu.numberOfItems - 1) }
        while menu.numberOfItems < count { menu.addItem(NSMenuItem()) }
        for (index, item) in menu.items.enumerated() {
            if delegate.menu?(menu, update: item, at: index, shouldCancel: false) == false { break }
        }
    }

    /// XCUITest scrolls an element into view before it clicks it.
    func reveal(_ object: NSObject, in window: NSWindow) {
        let parent = NSSelectorFromString("accessibilityParent")
        var current: NSObject? = object
        var depth = 0
        while let node = current, depth < 40 {
            if node !== object, let scroll = node as? NSScrollView, let document = scroll.documentView {
                let f = frame(of: object)
                let rect = document.convert(window.convertFromScreen(f), from: nil)
                if !scroll.documentVisibleRect.contains(NSPoint(x: rect.midX, y: rect.midY)) {
                    document.scrollToVisible(rect.insetBy(dx: -8, dy: -8))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    flushViews()
                }
            }
            current = node.responds(to: parent) ? node.perform(parent)?.takeUnretainedValue() as? NSObject : nil
            depth += 1
        }
    }

    func string(_ name: String, _ object: NSObject) -> String {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector), let value = object.perform(selector)?.takeUnretainedValue() else { return "" }
        if let text = value as? NSAttributedString { return text.string }
        return value as? String ?? "\(value)"
    }

    func flag(_ name: String, _ object: NSObject, default fallback: Bool) -> Bool {
        object.responds(to: NSSelectorFromString(name)) ? (object.value(forKey: name) as? Bool ?? fallback) : fallback
    }
}
