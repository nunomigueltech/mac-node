import AppKit
import UICore
import XCDriverCore

/// What one request line asks of the app. Every command is one of `macui`'s, with its options, and answers
/// with what `macui` would: the window's frame, the tree or the picture.
@MainActor
enum Commands {
    static var lastPoint: NSPoint?
    private static var server: Server { .shared }
    private static let windowWaitSeconds: TimeInterval = 20

    static func run(_ line: String, _ done: @escaping () -> Void) {
        let request: LiveRequest
        do {
            request = try DriverJSON.decodeLiveRequest(from: Data(line.utf8))
        } catch {
            say("unreadable request: \(error)")
            done()
            return
        }
        func answer(_ response: DriverResponse) {
            server.reply(response)
            done()
        }
        /// Waits for the app to be quiet, then answers.
        func answerWhenQuiet(_ response: @escaping () -> DriverResponse) {
            var since = Date(), last = ""
            let end = Date(timeIntervalSinceNow: 2)
            func tick() {
                let now = Picture.windows.map { "\($0.windowNumber):\($0.frame):\($0.firstResponder.map { ObjectIdentifier($0).hashValue } ?? 0)" }.joined()
                if now != last { last = now; since = Date() }
                if Date() > end || (Date().timeIntervalSince(since) >= 0.15 && Date().timeIntervalSince(server.popoverMoved) >= 0.45) {
                    answer(response())
                } else {
                    server.after(0.02, tick)
                }
            }
            server.after(0.05, tick)
        }
        func ok() -> DriverResponse { DriverResponse(id: request.id, window: canvasFrame) }
        do {
            switch request.command {
            case .hello:
                waitForWindow { shown in
                    guard shown else {
                        return answer(DriverResponse(id: request.id, exitCode: 70, message: "The app opened no window"))
                    }
                    Harness.switchOnAccessibility()
                    server.after(0.3) { answerWhenQuiet(ok) }
                }
            case .drag:
                throw MacUIError.invalidInput("drag is not supported in a live session")
            case .macui(let arguments):
                guard case .targetBound(_, let action) = try MacUICommandLine.parse(arguments) else {
                    throw MacUIError.invalidInput("\(arguments.first ?? "") is not supported in a live session")
                }
                switch action {
                case .capture:
                    guard let png = Picture.png() else { throw MacUIError.invalidInput("The app has no window to draw") }
                    answer(DriverResponse(id: request.id, window: canvasFrame, pngBase64: png.base64EncodedString()))
                case .tree(let maxDepth):
                    let tree = Elements.read().roots.map { $0.truncated(toDepth: maxDepth) }
                    answer(DriverResponse(id: request.id, window: canvasFrame, tree: tree))
                case .press(let query):
                    try press(query)
                    answerWhenQuiet(ok)
                case .click(let windowPoint):
                    let canvas = Picture.canvas
                    try press(at: NSPoint(x: canvas.minX + windowPoint.x, y: canvas.maxY - windowPoint.y))
                    answerWhenQuiet(ok)
                case .type:
                    type(request.text ?? "") { answerWhenQuiet(ok) }
                case .key(let key, let modifiers):
                    try send(key, modifiers)
                    answerWhenQuiet(ok)
                case .menu(let items):
                    try choose(items)
                    answerWhenQuiet(ok)
                case .terminate, .scroll, .resize:
                    throw MacUIError.invalidInput("\(arguments.first ?? "") is not supported in a live session")
                }
            }
        } catch {
            answer(DriverResponse(id: request.id, error: error))
        }
    }

    private static var canvasFrame: Frame? {
        let canvas = Picture.canvas
        return canvas.width > 0 ? Elements.topLeftFrame(of: canvas) : nil
    }

    private static func waitForWindow(_ done: @escaping (Bool) -> Void) {
        let end = Date(timeIntervalSinceNow: windowWaitSeconds)
        func poll() {
            let shown = server.visible.contains { $0.styleMask.contains(.titled) }
            if shown, NSApp.keyWindow != nil || Date() > end { return done(true) }
            if Date() > end { return done(false) }
            server.after(0.05, poll)
        }
        poll()
    }

    // MARK: pointer

    private static func press(_ query: ElementQuery) throws {
        let elements = Elements.read()
        let nodes = elements.roots.flatMap { $0.flattened() }
        let element = elements.elements[try query.indexOfSingleMatch(in: nodes)]
        if let item = element.object as? NSMenuItem {
            guard let menu = item.menu, item.isEnabled, item.submenu == nil, let index = menu.items.firstIndex(of: item) else {
                throw MacUIError.invalidInput("Menu item \(query.description) is disabled or has a submenu")
            }
            try checkStaysHidden(item)
            capturedMenu = nil
            menu.performActionForItem(at: index)
            return
        }
        try checkIsEnabled(element.object)
        if let window = element.window { server.reveal(element.object, in: window) }
        if elements.standInSegments.contains(ObjectIdentifier(element.object)) {
            if let window = element.window { makeKey(window) }
            return try pressThroughAccessibility(element.object, query)
        }
        let frame = server.frame(of: element.object)
        guard frame.width > 0, frame.height > 0 else {
            throw MacUIError.invalidInput("The element with \(query.description) has no place on screen")
        }
        let centre = NSPoint(x: frame.midX, y: frame.midY)
        guard VirtualMouse.topWindow(at: centre) === element.window else {
            throw MacUIError.invalidInput("The element with \(query.description) is covered by another window or is off screen")
        }
        try press(at: centre)
    }

    private static func press(at point: NSPoint) throws {
        guard let window = VirtualMouse.topWindow(at: point) else { throw MacUIError.invalidInput("No window at that point") }
        if let hit = window.accessibilityHitTest(point) as? NSObject { try checkIsEnabled(hit) }
        capturedMenu = nil
        makeKey(window)
        VirtualMouse.move(to: point)
        lastPoint = point
        let local = window.convertPoint(fromScreen: point)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: local, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0)
            else { continue }
            server.post(event)
        }
    }

    private static func checkIsEnabled(_ object: NSObject) throws {
        let node = Elements.node(of: object)
        guard !node.isDisabledControl else {
            let name = node.identifier ?? node.label ?? node.role
            throw MacUIError.invalidInput("\(name.debugDescription) is disabled")
        }
    }

    /// For a segment with no frame of its own: its press action reaches that segment and no other. The pointer
    /// does not move.
    private static func pressThroughAccessibility(_ object: NSObject, _ query: ElementQuery) throws {
        guard object.responds(to: NSSelectorFromString("accessibilityPerformPress")),
            object.value(forKey: "accessibilityPerformPress") as? Bool == true
        else {
            throw MacUIError.invalidInput("The segment with \(query.description) has no frame of its own and cannot be pressed")
        }
        capturedMenu = nil
    }

    /// A click on a window of the real app makes it key before anything else, so that the click and the keys
    /// after it reach that window.
    private static func makeKey(_ window: NSWindow) {
        guard !window.isKeyWindow, window.canBecomeKey else { return }
        window.makeKey()
        if window.canBecomeMain { window.makeMain() }
    }

    // MARK: keys

    private static let keysPerTurn = 20

    private static func type(_ text: String, _ done: @escaping () -> Void) {
        var characters = Array(text)
        func next() {
            if characters.isEmpty { return done() }
            // Several keys for each turn of the run loop: the app then lays out and counts once for all of them.
            for character in characters.prefix(keysPerTurn) {
                let code: UInt16 = character == "\n" ? 36 : character == "\t" ? 48 : 0
                server.key(character == "\n" ? "\r" : String(character), code: code, modifiers: [])
            }
            characters.removeFirst(min(keysPerTurn, characters.count))
            server.after(0.005, next)
        }
        next()
    }

    private static let namedKeyCharacters: [String: String] = [
        "return": "\r", "escape": "\u{1b}", "tab": "\t", "space": " ", "delete": "\u{7f}", "forward-delete": "\u{F728}",
        "up": "\u{F700}", "down": "\u{F701}", "left": "\u{F702}", "right": "\u{F703}", "home": "\u{F729}", "end": "\u{F72B}",
        "page-up": "\u{F72C}", "page-down": "\u{F72D}", "equal": "=", "minus": "-",
    ]

    private static func send(_ key: Key, _ modifiers: [Modifier]) throws {
        try checkStaysInApp(key, modifiers)
        var flags: NSEvent.ModifierFlags = []
        for modifier in modifiers {
            switch modifier {
            case .cmd: flags.insert(.command)
            case .shift: flags.insert(.shift)
            case .option: flags.insert(.option)
            case .control: flags.insert(.control)
            }
        }
        if ["up", "down", "left", "right"].contains(key.name) { flags.formUnion([.numericPad, .function]) }
        let plain = namedKeyCharacters[key.name] ?? key.name
        let characters = flags.contains(.shift) ? plain.uppercased() : plain
        if flags.contains(.command) || flags.contains(.control) {
            // A real key equivalent validates the menu first; a background app's menus can be stale.
            for menu in NSApp.mainMenu?.items.compactMap(\.submenu) ?? [] { server.refresh(menu) }
        }
        server.key(characters, code: key.macKeyCode, modifiers: flags)
    }

    /// Look Up and the character viewer are windows of another process, which would be visible on the desktop.
    private static func checkStaysInApp(_ key: Key, _ modifiers: [Modifier]) throws {
        let isSystemChord = modifiers.contains(.cmd) && modifiers.contains(.control) && ["d", "space"].contains(key.name)
        guard !isSystemChord else {
            throw MacUIError.refused("control-cmd-\(key.name) opens a system window; it is not allowed in a live session")
        }
    }

    // MARK: menus

    /// The action is replaced in any case; this tells the caller why nothing happens.
    private static func checkStaysHidden(_ item: NSMenuItem) throws {
        guard let action = item.action, desktopChangingActions.contains(NSStringFromSelector(action)) else { return }
        throw MacUIError.refused("\(item.title.debugDescription) is not available in a live session")
    }

    private static func choose(_ path: [String]) throws {
        var menu = NSApp.mainMenu
        for (depth, title) in path.enumerated() {
            guard let here = menu else { throw MacUIError.invalidInput("\(path[depth - 1]) has no submenu") }
            if depth > 0 { server.refresh(here) }
            guard let index = here.items.firstIndex(where: { $0.title == title || $0.submenu?.title == title }) else {
                let titles = here.items.filter { !$0.isSeparatorItem && !$0.isHidden }.map { $0.submenu?.title ?? $0.title }
                throw MacUIError.invalidInput("No menu item \(title.debugDescription) among: \(titles.joined(separator: ", "))")
            }
            let item = here.items[index]
            if depth == path.count - 1 {
                guard item.submenu == nil else { throw MacUIError.invalidInput("\(title) is a submenu; name an item in it") }
                guard item.isEnabled else { throw MacUIError.invalidInput("Menu item \(title.debugDescription) is disabled") }
                try checkStaysHidden(item)
                here.performActionForItem(at: index)
                return
            }
            menu = item.submenu
        }
    }
}
