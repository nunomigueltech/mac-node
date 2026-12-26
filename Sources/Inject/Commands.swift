import AppKit
import UICore
import XCDriverCore

/// What one request line asks of the app. Every command is one of `macui`'s, with its options, and answers
/// with what `macui` would: the window's frame, the tree or the picture.
@MainActor
enum Commands {
    static var lastPoint: NSPoint?
    static var server: Server { .shared }
    private static let windowWaitSeconds: TimeInterval = 20
    private static let databaseWaitSeconds: TimeInterval = 3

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
            VirtualMouse.modifiers = []
            var response = response
            // At the start no request has asked the app anything, so a dialog blocked until then fails nothing.
            if request.command == .hello { blockedDialogs = [] }
            // A dialog stays unreported until an answer that succeeded otherwise can name it.
            if response.exitCode == 0, let title = blockedDialogs.first {
                blockedDialogs = []
                let named = title.isEmpty ? "" : ": \(title.debugDescription)"
                response = DriverResponse(
                    id: request.id,
                    error: MacUIError.invalidInput("The app asked something in a dialog that a live app cannot show\(named). "
                        + "The app may show no further dialog: start a new session"))
            }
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
        /// The answer to `hello`.
        func describeStartedCopy() -> DriverResponse {
            let databases = Harness.openDatabases()
            if let problem = OpenDatabase.findProblem(databases) {
                return DriverResponse(id: request.id, exitCode: 70, message: problem)
            }
            var response = ok()
            response.openDatabases = databases.map(\.path)
            return response
        }
        do {
            switch request.command {
            case .hello:
                waitForWindow { shown in
                    guard shown else {
                        return answer(DriverResponse(id: request.id, exitCode: 70, message: "The app opened no window"))
                    }
                    Harness.switchOnAccessibility()
                    server.after(0.3) { waitForOpenDatabase { answerWhenQuiet(describeStartedCopy) } }
                }
            case .quit:
                answer(ok())
                server.after(0.1) {
                    Harness.removeCleanStorePreferences()
                    NSApp.terminate(nil)
                }
            case .drag(let gesture):
                try drag(gesture) { error in
                    if let error { return answer(DriverResponse(id: request.id, error: error)) }
                    answerWhenQuiet(ok)
                }
            case .click(let target, let button, let count, let modifiers):
                try click(target, button: button, count: count, modifiers: modifiers)
                answerWhenQuiet(ok)
            case .clickElement(let element, let button):
                try press(element, button: button)
                answerWhenQuiet(ok)
            case .hover(let target):
                try hover(target)
                answerWhenQuiet(ok)
            case .menuList(let path):
                answer(DriverResponse(id: request.id, window: canvasFrame, menu: try listMenu(path)))
            case .macui(let arguments):
                guard case .targetBound(_, let action) = try MacUICommandLine.parse(arguments) else {
                    throw MacUIError.invalidInput("\(arguments.first ?? "") is not supported in a live app")
                }
                switch action {
                case .capture:
                    guard let png = Picture.png() else { throw MacUIError.invalidInput(noWindowMessage) }
                    answer(DriverResponse(id: request.id, window: canvasFrame, pngBase64: png.base64EncodedString()))
                case .tree(let maxDepth):
                    let elements = Elements.read()
                    var response = DriverResponse(
                        id: request.id, window: canvasFrame, tree: elements.roots.map { $0.truncated(toDepth: maxDepth) })
                    response.facts = elements.facts()
                    answer(response)
                case .press(let query):
                    try press(query)
                    answerWhenQuiet(ok)
                case .click(let windowPoint):
                    try press(at: screenPoint(of: windowPoint))
                    answerWhenQuiet(ok)
                case .type:
                    guard capturedMenu == nil else { throw makeOpenMenuError("text") }
                    type(request.text ?? "") { answerWhenQuiet(ok) }
                case .key(let key, let modifiers):
                    try send(key, modifiers)
                    answerWhenQuiet(ok)
                case .menu(let items):
                    try choose(items)
                    answerWhenQuiet(ok)
                case .scroll(let direction, let amount, let windowPoint):
                    try scroll(direction, amount: amount, at: windowPoint) { error in
                        if let error { return answer(DriverResponse(id: request.id, error: error)) }
                        answerWhenQuiet(ok)
                    }
                case .resize(let width, let height):
                    let requested = Size(width: Double(width), height: Double(height))
                    let window = try resizeMainWindow(to: requested)
                    // Read once the app is quiet: SwiftUI can take a size back.
                    answerWhenQuiet {
                        do {
                            let reached = Size(width: window.frame.width, height: window.frame.height)
                            try WindowResize.checkReached(reached, requested: requested)
                            return ok()
                        } catch {
                            return DriverResponse(id: request.id, error: error)
                        }
                    }
                case .terminate:
                    throw MacUIError.invalidInput("\(arguments.first ?? "") is not supported in a live app")
                }
            }
        } catch {
            answer(DriverResponse(id: request.id, error: error))
        }
    }

    private static let noWindowMessage =
        "The app has no open window (cmd-W closes it). Reopen it from the Window menu with menu_select, "
        + "for Carrel Writer: [\"Window\", \"Carrel Writer\"]"

    /// Gives the main window the size, within the limits that hold when a user resizes it, and keeps its top left
    /// corner. Returns the window.
    private static func resizeMainWindow(to requested: Size) throws -> NSWindow {
        let titled = server.visible.filter { $0.styleMask.contains(.titled) && !($0 is NSPanel) && $0.sheetParent == nil }
        guard let window = NSApp.mainWindow.flatMap({ $0.isVisible && $0.sheetParent == nil ? $0 : nil }) ?? titled.first
        else { throw MacUIError.invalidInput(noWindowMessage) }
        guard window.styleMask.contains(.resizable) else { throw MacUIError.invalidInput("The window cannot be resized") }
        let contentMinimum = window.frameRect(forContentRect: NSRect(origin: .zero, size: window.contentMinSize)).size
        let wanted = NSSize(
            width: min(max(requested.width, window.minSize.width, contentMinimum.width), window.maxSize.width),
            height: min(max(requested.height, window.minSize.height, contentMinimum.height), window.maxSize.height))
        let size = window.delegate?.windowWillResize?(window, to: wanted) ?? wanted
        window.setFrame(
            NSRect(x: window.frame.minX, y: window.frame.maxY - size.height, width: size.width, height: size.height),
            display: true)
        return window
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

    /// The store can open a moment after the window, so its file is waited for before it is looked at.
    private static func waitForOpenDatabase(_ done: @escaping () -> Void) {
        let end = Date(timeIntervalSinceNow: databaseWaitSeconds)
        func poll() {
            guard Harness.openDatabases().isEmpty, Date() < end else { return done() }
            server.after(0.05, poll)
        }
        poll()
    }

    // MARK: pointer

    /// The element that `query` names, with its node of the tree.
    static func findElement(_ query: ElementQuery) throws -> (element: Elements.Element, node: AccessibilityNode, isStandIn: Bool) {
        let elements = Elements.read()
        let nodes = elements.roots.flatMap { $0.flattened() }
        // An open menu lies over the windows, so its items are meant first; it is the last root.
        let menuNodes = capturedMenu == nil ? [] : elements.roots.last?.flattened() ?? []
        let isInMenu = menuNodes.contains { node in
            switch query {
            case .identifier(let identifier): node.identifier == identifier
            case .label(let label): node.label == label
            }
        }
        let index = try isInMenu
            ? nodes.count - menuNodes.count + query.indexOfSingleMatch(in: menuNodes)
            : query.indexOfSingleMatch(in: nodes)
        let element = elements.elements[index]
        return (element, nodes[index], elements.standInSegments.contains(ObjectIdentifier(element.object)))
    }

    /// The point the pointer goes to for the element, scrolled into view unless `reveals` is false. Refuses a disabled or covered
    /// element. A stand-in segment has a false frame of its own, so `standInFrame`, its group's, is used.
    static func centre(
        of element: Elements.Element, standInFrame: Frame?, _ query: ElementQuery, reveals: Bool = true
    ) throws -> NSPoint {
        try checkIsEnabled(element.object)
        if reveals, let window = element.window { server.reveal(element.object, in: window) }
        let frame = standInFrame.map {
            NSRect(x: $0.x, y: Elements.primaryHeight - $0.y - $0.height, width: $0.width, height: $0.height)
        } ?? server.frame(of: element.object)
        guard frame.width > 0, frame.height > 0 else {
            throw MacUIError.invalidInput("The element with \(query.description) has no place on screen")
        }
        let point = Elements.pointerTarget(of: element.object, in: frame)
        guard VirtualMouse.topWindow(at: point) === element.window else {
            throw MacUIError.invalidInput("The element with \(query.description) is covered by another window or is off screen")
        }
        return point
    }

    static func press(_ query: ElementQuery, button: MouseButton = .left, count: Int = 1) throws {
        try press(findElement(query), query, button: button, count: count)
    }

    static func press(_ listed: ElementReference, button: MouseButton) throws {
        let elements = Elements.read()
        let nodes = elements.roots.flatMap { $0.flattened() }
        let index = listed.index
        guard nodes.indices.contains(index), ElementReference(index: index, node: nodes[index]) == listed else {
            throw MacUIError.invalidInput("The element moved or left since the tree was read")
        }
        let element = elements.elements[index]
        let name = ElementQuery.identifier(nodes[index].identifier ?? nodes[index].label ?? nodes[index].role)
        let isStandIn = elements.standInSegments.contains(ObjectIdentifier(element.object))
        try press((element, nodes[index], isStandIn), name, button: button, count: 1)
    }

    private static func press(
        _ found: (element: Elements.Element, node: AccessibilityNode, isStandIn: Bool), _ query: ElementQuery,
        button: MouseButton, count: Int
    ) throws {
        let (element, node, isStandIn) = found
        if let item = element.object as? NSMenuItem {
            guard let menu = item.menu, item.isEnabled, item.submenu == nil, let index = menu.items.firstIndex(of: item) else {
                throw MacUIError.invalidInput("Menu item \(query.description) is disabled or has a submenu")
            }
            guard VirtualMouse.modifiers.isEmpty else {
                throw MacUIError.invalidInput("A menu item cannot be clicked with modifier keys")
            }
            try checkStaysHidden(item)
            capturedMenu = nil
            menu.performActionForItem(at: index)
            return
        }
        if isStandIn, button != .left || count != 1 || !VirtualMouse.modifiers.isEmpty { throw makeStandInError(query) }
        let point = try centre(of: element, standInFrame: isStandIn ? node.frame : nil, query)
        guard isStandIn else { return try press(at: point, button: button, count: count) }
        if let window = element.window { makeKey(window) }
        try pressThroughAccessibility(element.object, query)
    }

    static func makeStandInError(_ query: ElementQuery) -> MacUIError {
        .invalidInput(
            "The segment with \(query.description) has no frame of its own: only a single left click reaches it")
    }

    static func press(at point: NSPoint, button: MouseButton = .left, count: Int = 1) throws {
        guard let window = VirtualMouse.topWindow(at: point) else { throw MacUIError.invalidInput("No window at that point") }
        if let hit = window.accessibilityHitTest(point) as? NSObject { try checkIsEnabled(hit) }
        capturedMenu = nil
        makeKey(window)
        VirtualMouse.move(to: point)
        lastPoint = point
        let local = window.convertPoint(fromScreen: point)
        let types: [NSEvent.EventType] = button == .right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
        for click in 1...count {
            for type in types {
                guard let event = NSEvent.mouseEvent(
                    with: type, location: local, modifierFlags: VirtualMouse.modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: click, clickCount: click,
                    pressure: type == types[0] ? 1 : 0)
                else { continue }
                server.post(event)
            }
        }
    }

    static func checkIsEnabled(_ object: NSObject) throws {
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
    static func makeKey(_ window: NSWindow) {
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
                server.type(character == "\n" ? "\r" : String(character), code: code)
            }
            characters.removeFirst(min(keysPerTurn, characters.count))
            server.after(0.005, next)
        }
        next()
    }

    private static let namedKeyCharacters: [String: String] = [
        "return": "\r", "escape": "\u{1b}", "tab": "\t", "space": " ", "delete": "\u{7f}", "forward-delete": "\u{F728}",
        "up": "\u{F700}", "down": "\u{F701}", "left": "\u{F702}", "right": "\u{F703}", "home": "\u{F729}", "end": "\u{F72B}",
        "page-up": "\u{F72C}", "page-down": "\u{F72D}", "equal": "=", "minus": "-", "comma": ",", "period": ".",
        "slash": "/", "left-bracket": "[", "right-bracket": "]", "semicolon": ";", "quote": "'", "backslash": "\\",
        "grave": "`",
    ]
    static func flags(of modifiers: [Modifier]) -> NSEvent.ModifierFlags {
        modifiers.reduce(into: []) { flags, modifier in
            switch modifier {
            case .cmd: flags.insert(.command)
            case .shift: flags.insert(.shift)
            case .option: flags.insert(.option)
            case .control: flags.insert(.control)
            }
        }
    }

    private static func send(_ key: Key, _ modifiers: [Modifier]) throws {
        // While a menu is open it gets the keys, not the window behind it; a shortcut still goes to the app.
        if let menu = capturedMenu, !modifiers.contains(.cmd) { return try press(key, inOpen: menu) }
        var flags = flags(of: modifiers)
        if ["up", "down", "left", "right"].contains(key.name) { flags.formUnion([.numericPad, .function]) }
        let plain = namedKeyCharacters[key.name] ?? key.name
        // A menu matches its key equivalent against the unshifted letter and the shift flag.
        let isShiftedText = flags.contains(.shift) && !flags.contains(.command)
        // A keyboard types a character of its own for Shift-Tab, and only that one moves the focus back.
        let isBackTab = key.name == "tab" && flags.contains(.shift)
        let characters = isBackTab ? "\u{19}"
            : isShiftedText ? KeyChord.shiftedPunctuation[plain] ?? plain.uppercased() : plain
        if flags.contains(.command) || flags.contains(.control) {
            // A real key equivalent validates the menu first; a background app's menus can be stale.
            for menu in NSApp.mainMenu?.items.compactMap(\.submenu) ?? [] { server.refresh(menu) }
        }
        let events = server.makeKeyEvents(
            characters, code: key.macKeyCode, modifiers: flags, composesWithDeadKey: true)
        // The keyboard layout gives a shortcut's event its characters, which need not be the ones named here.
        if let event = events.first { try checkStaysInApp(event.charactersIgnoringModifiers ?? "", flags) }
        events.forEach(server.post)
    }

    /// Refuses what would put a window of another process, or a menu, on the desktop.
    private static func checkStaysInApp(_ characters: String, _ flags: NSEvent.ModifierFlags) throws {
        func chord(_ key: String, _ flags: NSEvent.ModifierFlags) -> KeyChord {
            let held = Modifier.allCases.filter { flags.rawValue & UInt($0.eventFlagMask) != 0 }
            return KeyChord(key: key, modifiers: Set(held))
        }
        let typed = chord(characters, flags)
        guard !typed.opensSystemWindow else {
            throw MacUIError.refused("This shortcut opens a system window; it is not allowed in a live app")
        }
        guard !typed.opensHelpSearch else {
            throw MacUIError.refused("shift-cmd-slash opens the Help menu; it is not allowed in a live app")
        }
        // A service is another process, and its key equivalent would run it without its menu item being chosen.
        guard flags.contains(.command) || flags.contains(.control), let servicesMenu = NSApp.servicesMenu else { return }
        server.refresh(servicesMenu)
        func items(of menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { [$0] + ($0.submenu.map(items) ?? []) }
        }
        let service = items(of: servicesMenu).first {
            !$0.keyEquivalent.isEmpty && chord($0.keyEquivalent, $0.keyEquivalentModifierMask) == typed
        }
        if let service { try checkStaysHidden(service) }
    }

    // MARK: menus

    /// What the open menu does with a key: the arrows move its highlight over the enabled items, Return chooses the
    /// highlighted one and Escape closes it. AppKit starts in a menu with a checked item at that item or not, by the
    /// kind of control, so the arrows are refused there.
    private static func press(_ key: Key, inOpen menu: NSMenu) throws {
        switch key.name {
        case "escape": capturedMenu = nil
        case "up", "down":
            guard !menu.items.contains(where: { $0.state == .on }) else { throw makeOpenMenuError(key.name) }
            let choosable = menu.items.indices.filter {
                let item = menu.items[$0]
                return item.isEnabled && !item.isHidden && !item.isSeparatorItem
            }
            let next = key.name == "down"
                ? choosable.first { $0 > highlightedMenuIndex ?? -1 } ?? choosable.last
                : choosable.last { $0 < highlightedMenuIndex ?? menu.items.count } ?? choosable.first
            highlightedMenuIndex = next
        case "return":
            guard let index = highlightedMenuIndex, menu.items[index].submenu == nil else { throw makeOpenMenuError(key.name) }
            try checkStaysHidden(menu.items[index])
            capturedMenu = nil
            menu.performActionForItem(at: index)
        default: throw makeOpenMenuError(key.name)
        }
    }

    private static func makeOpenMenuError(_ input: String) -> MacUIError {
        .invalidInput("A menu is open, and a live app cannot give it \(input): click one of its items, or press escape")
    }

    /// Told by action and by the system's Services menu, never by title, which is translated.
    static func isAvailable(_ item: NSMenuItem) -> Bool {
        var menu = item.menu
        while let here = menu {
            if here === NSApp.servicesMenu { return false }
            menu = here.supermenu
        }
        guard let action = item.action.map(NSStringFromSelector) else { return true }
        return !desktopChangingActions.contains(action) && !otherProcessActions.contains(action)
    }

    /// Choosing such an item would change what the owner of the desktop sees or hears, or nothing at all would
    /// happen where the action is replaced; this tells the caller why.
    private static func checkStaysHidden(_ item: NSMenuItem) throws {
        guard !isAvailable(item) else { return }
        throw MacUIError.refused("\(item.title.debugDescription) is not available in a live app")
    }

    static func findItem(_ title: String, in menu: NSMenu) throws -> (item: NSMenuItem, index: Int) {
        guard let index = menu.items.firstIndex(where: { $0.title == title || $0.submenu?.title == title }) else {
            let titles = menu.items.filter { !$0.isSeparatorItem && !$0.isHidden }.map { $0.submenu?.title ?? $0.title }
            throw MacUIError.invalidInput("No menu item \(title.debugDescription) among: \(titles.joined(separator: ", "))")
        }
        return (menu.items[index], index)
    }

    /// The menu that `path` leads to in the menu bar, brought up to date; with an empty path, the menu bar.
    static func findMenu(_ path: some Sequence<String>) throws -> NSMenu {
        guard var menu = NSApp.mainMenu else { throw MacUIError.invalidInput("The app has no menu bar") }
        for title in path {
            // A menu may hold a plain or hidden item of the same title before the submenu.
            let namesake = menu.items.first { !$0.isHidden && ($0.title == title || $0.submenu?.title == title) && $0.hasSubmenu }
            guard let submenu = try namesake?.submenu ?? findItem(title, in: menu).item.submenu else {
                throw MacUIError.invalidInput("\(title) has no submenu")
            }
            server.refresh(submenu)
            menu = submenu
        }
        return menu
    }

    private static func choose(_ path: [String]) throws {
        guard let title = path.last else { return }
        let menu = try findMenu(path.dropLast())
        let (item, index) = try findItem(title, in: menu)
        guard item.submenu == nil else { throw MacUIError.invalidInput("\(title) is a submenu; name an item in it") }
        guard item.isEnabled else { throw MacUIError.invalidInput("Menu item \(title.debugDescription) is disabled") }
        try checkStaysHidden(item)
        capturedMenu = nil
        menu.performActionForItem(at: index)
    }
}
