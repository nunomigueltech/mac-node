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
        var isAnswered = false
        func answer(_ response: DriverResponse) {
            // A glide that a dialog interrupted ends once the dialog is answered, after its request has had its reply.
            guard !isAnswered else { return }
            isAnswered = true
            VirtualMouse.modifiers = []
            var response = response
            // At the start no request has asked the app anything, so a dialog blocked until then fails nothing.
            if request.command == .hello { blockedDialogs = [] }
            if response.exitCode == 0, !unreportedFailures.isEmpty {
                response = DriverResponse(id: request.id, error: MacUIError.invalidInput(unreportedFailures.removeFirst()))
            }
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
        func ok() -> DriverResponse { DriverResponse(id: request.id, window: pictureFrame) }
        /// The answer to `hello`.
        func describeStartedCopy() -> DriverResponse {
            let databases = Harness.openDatabases()
            if let problem = OpenDatabase.findProblem(databases) {
                return DriverResponse(id: request.id, exitCode: 70, message: problem)
            }
            if environment[KeyboardNavigation.environmentVariable] != nil, !NSApp.isFullKeyboardAccessEnabled {
                return DriverResponse(id: request.id, exitCode: 70, message: KeyboardNavigation.Problem.offInAppKit.rawValue)
            }
            var response = ok()
            response.openDatabases = databases.map(\.path)
            return response
        }
        /// The answer to `capture`.
        func describePicture() -> DriverResponse {
            guard let png = Picture.png() else {
                return DriverResponse(id: request.id, error: MacUIError.invalidInput(DriverWire.noWindowMessage))
            }
            var response = DriverResponse(id: request.id, window: pictureFrame, pngBase64: png.base64EncodedString())
            response.cursor = Cursor.shapeName
            return response
        }
        /// The end of an action that may go on after it returns.
        func finish(_ error: Error?) {
            if let error { return answer(DriverResponse(id: request.id, error: error)) }
            answerWhenQuiet(ok)
        }
        VirtualMouse.onDialogDuringGlide = { answer(DriverResponse(id: request.id, error: $0)) }
        do {
            if UIKitApp.isCurrentProcess { try UIKitApp.checkWorks(request.command) }
            switch request.command {
            case .hello:
                waitForWindow { shown in
                    guard shown else {
                        return answer(DriverResponse(id: request.id, exitCode: 70, message: "The app opened no window"))
                    }
                    UIKitApp.waitForPhoneSize { problem in
                        if let problem { return answer(DriverResponse(id: request.id, exitCode: 70, message: problem)) }
                        Harness.switchOnAccessibility()
                        server.after(0.3) { waitForOpenDatabase { answerWhenQuiet(describeStartedCopy) } }
                    }
                }
            case .quit:
                answer(ok())
                server.after(0.1) {
                    Harness.removeCleanStorePreferences()
                    NSApp.terminate(nil)
                }
            case .drag(let gesture):
                try drag(gesture, finish)
            case .click(let target, let button, let count, let modifiers):
                try click(target, button: button, count: count, modifiers: modifiers, finish)
            case .clickElement(let element, let button):
                try press(element, button: button, finish)
            case .hover(let target):
                try hover(target)
                answerWhenQuiet(ok)
            case .provideFile(let path):
                let bytes = request.text.flatMap { Data(base64Encoded: $0) }
                guard bytes != nil || request.text == nil else {
                    throw MacUIError.invalidInput("No bytes for \(path.debugDescription)")
                }
                try ProvidedFiles.add(bytes, at: path)
                answer(ok())
            case .appearance(let mode):
                try setSystemAppearance(mode)
                answerWhenQuiet(ok)
            case .menuList(let path):
                answer(DriverResponse(id: request.id, window: pictureFrame, menu: try listMenu(path)))
            case .audit(let types):
                // A copy that crashes during an audit leaves the first line without the second.
                say("AUDIT started")
                AccessibilityAudit.run(types: types) { outcome in
                    say("AUDIT ended")
                    switch outcome {
                    case .success(let audit):
                        var response = ok()
                        response.findings = audit.findings
                        response.skipped = audit.skipped
                        answer(response)
                    case .failure(let error): answer(DriverResponse(id: request.id, error: error))
                    }
                }
            case .macui(var arguments):
                // fn is no `Modifier`: a system shortcut would slip past the checks that compare modifier sets.
                let holdsFunction = arguments.suffix(2) == ["--modifier", "fn"]
                if holdsFunction { arguments.removeLast(2) }
                guard case .targetBound(_, let action) = try MacUICommandLine.parse(arguments) else {
                    throw MacUIError.invalidInput("\(arguments.first ?? "") is not supported in a live app")
                }
                switch action {
                case .capture:
                    // What the pointer comes to may open a dialog: its loop would hold a capture that waits for it here.
                    runUntilReturnOrNestedLoop({
                        VirtualMouse.updateUnderRestingPointer()
                        return nil
                    }) { _ in
                        server.after(0.1) { answer(describePicture()) }
                    }
                case .tree(let maxDepth):
                    let elements = Elements.read()
                    let facts = elements.facts()
                    let keyWindow = server.keyWindow
                    let roots = NodeFacts.markFocus(
                        in: elements.roots, facts: facts,
                        isInKeyWindow: elements.elements.map { $0.window === keyWindow })
                    var response = DriverResponse(
                        id: request.id, window: pictureFrame, tree: roots.map { $0.truncated(toDepth: maxDepth) })
                    response.facts = facts
                    answer(response)
                case .press(let query):
                    try press(query, finish)
                case .click(let windowPoint):
                    try press(at: screenPoint(of: windowPoint))
                    answerWhenQuiet(ok)
                case .type:
                    guard capturedMenu == nil else { throw makeOpenMenuError("text") }
                    if UIKitApp.isCurrentProcess { try UIKitApp.checkHasFocusedField(in: server.keyWindow) }
                    type(request.text ?? "") { answerWhenQuiet(ok) }
                case .key(let key, let modifiers):
                    guard !holdsFunction || key.name == "f" && modifiers.isEmpty else {
                        throw MacUIError.invalidInput("Of the fn shortcuts, only fn-F works in a live app")
                    }
                    try send(key, modifiers, holdsFunction: holdsFunction, finish)
                case .menu(let items):
                    try choose(items, finish)
                case .scroll(let direction, let amount, let windowPoint):
                    try scroll(direction, amount: amount, at: windowPoint, finish)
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

    /// Gives the main window the size, within the limits that hold when a user resizes it, and keeps its top left
    /// corner. Returns the window.
    private static func resizeMainWindow(to requested: Size) throws -> NSWindow {
        let titled = server.visible.filter { $0.styleMask.contains(.titled) && !($0 is NSPanel) && $0.sheetParent == nil }
        guard let window = NSApp.mainWindow.flatMap({ $0.isVisible && $0.sheetParent == nil ? $0 : nil }) ?? titled.first
        else { throw MacUIError.invalidInput(DriverWire.noWindowMessage) }
        try checkIsNotBehindModalDialog(window)
        // As for a drag, and as for a user. A new frame would also be lost on leaving full screen.
        guard !isInImitatedFullScreen(window) else {
            throw MacUIError.invalidInput(
                "The window is in full screen and cannot be resized: choose Exit Full Screen first")
        }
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

    /// The frame of the whole picture: the canvas, and in a Mac Catalyst copy the label below it.
    private static var pictureFrame: Frame? {
        let canvas = Picture.canvas
        return canvas.width > 0 ? UIKitApp.pictureFrame(of: Elements.topLeftFrame(of: canvas)) : nil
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

    /// Runs app code that may wait for an answer in a run loop of its own, as a modal dialog does and as a quit that
    /// the app puts off does. `done` is called once: when `work` returns, or as soon as such a loop runs, which only a
    /// later request may end.
    static func runUntilReturnOrNestedLoop(_ work: () -> Error?, _ done: @escaping (Error?) -> Void) {
        var isDone = false
        // While `work` runs, a timer of the main run loop fires only from a loop that `work` runs.
        let watch = Timer(timeInterval: 0.05, repeats: false) { _ in
            MainActor.assumeIsolated {
                isDone = true
                done(nil)
            }
        }
        RunLoop.main.add(watch, forMode: .common)
        let error = work()
        watch.invalidate()
        if !isDone { done(error) }
    }

    // MARK: pointer

    /// An element with its node of the tree and, for a stand-in segment, its place in its group.
    typealias ListedElement = (element: Elements.Element, node: AccessibilityNode, standIn: Elements.StandInPlace?)

    /// The element that `query` names, with its node of the tree.
    static func findElement(_ query: ElementQuery) throws -> ListedElement {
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
        return (element, nodes[index], elements.standInSegments[ObjectIdentifier(element.object)])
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
        if let uiElement = element.object as? UIKitElement, !uiElement.canBeClicked(at: point) {
            throw MacUIError.invalidInput(
                "The element with \(query.description) is covered by a bar or another view, or is scrolled out of sight")
        }
        return point
    }

    static func press(
        _ query: ElementQuery, button: MouseButton = .left, count: Int = 1, _ done: @escaping (Error?) -> Void
    ) throws {
        try press(findElement(query), query, button: button, count: count, done)
    }

    static func press(_ listed: ElementReference, button: MouseButton, _ done: @escaping (Error?) -> Void) throws {
        let elements = Elements.read()
        let nodes = elements.roots.flatMap { $0.flattened() }
        let index = listed.index
        guard nodes.indices.contains(index), ElementReference(index: index, node: nodes[index]) == listed else {
            throw MacUIError.invalidInput(ElementReference.movedMessage)
        }
        let element = elements.elements[index]
        let name = ElementQuery.identifier(nodes[index].identifier ?? nodes[index].label ?? nodes[index].role)
        let standIn = elements.standInSegments[ObjectIdentifier(element.object)]
        try press((element, nodes[index], standIn), name, button: button, count: 1, done)
    }

    private static func press(
        _ listed: ListedElement, _ query: ElementQuery, button: MouseButton, count: Int,
        _ done: @escaping (Error?) -> Void
    ) throws {
        let (element, _, standIn) = listed
        if let item = element.object as? NSMenuItem {
            guard let menu = item.menu, item.isEnabled else {
                throw MacUIError.invalidInput("Menu item \(query.description) is disabled")
            }
            guard VirtualMouse.modifiers.isEmpty else {
                throw MacUIError.invalidInput("A menu item cannot be clicked with modifier keys")
            }
            guard !item.hasSubmenu else {
                try checkIsReachable(item)
                try point(at: item)
                return done(nil)
            }
            return try choose(item, in: menu, done)
        }
        // XCUITest brings a window that it is asked to click to the front first.
        if let target = element.object as? NSWindow { makeKey(target) }
        guard let standIn else {
            try press(at: centre(of: element, standInFrame: nil, query), button: button, count: count)
            return done(nil)
        }
        if button != .left || count != 1 || !VirtualMouse.modifiers.isEmpty { throw makeStandInError(query) }
        try pressStandIn(listed, standIn, query, done)
    }

    /// A stand-in segment does not say where it is drawn. The pointer clicks its equal share of the group and, where
    /// that does not select it, the centre of its own frame, as XCUITest does: the app's own gesture runs, with the
    /// focus it may give. Where neither selects the segment the click fails, so that the segment's press action cannot
    /// stand in for the app's gesture. It waits on later turns of the run loop: the gesture may open a modal dialog.
    private static func pressStandIn(
        _ listed: ListedElement, _ place: Elements.StandInPlace, _ query: ElementQuery,
        _ done: @escaping (Error?) -> Void
    ) throws {
        let window = listed.element.window
        let dialogBefore = NSApp.modalWindow, sheetBefore = window?.attachedSheet
        func hasOpenedDialog() -> Bool {
            let isNewModal = NSApp.modalWindow != nil && NSApp.modalWindow !== dialogBefore
            let isNewSheet = window?.attachedSheet != nil && window?.attachedSheet !== sheetBefore
            return isNewModal || isNewSheet
        }
        var frames = [listed.node.frame.equalShare(at: place.index, of: place.count), place.ownFrame]
        func clickNextFrame() throws {
            let frame = frames.removeFirst()
            try press(at: centre(of: listed.element, standInFrame: frame, query))
            let end = Date(timeIntervalSinceNow: 0.5)
            func look() {
                if hasOpenedDialog() || isSelectedStandIn(listed.node, in: window) { return done(nil) }
                if Date() < end { return server.after(0.1, look) }
                guard !frames.isEmpty else {
                    return done(MacUIError.invalidInput(
                        "The segment with \(query.description) has no frame of its own, and a click where it should be "
                            + "drawn did not select it"))
                }
                do { try clickNextFrame() } catch { done(error) }
            }
            server.after(0.1, look)
        }
        try clickNextFrame()
    }

    /// Whether the stand-in segment with this node's label and identifier is selected now in `window`. Selecting a
    /// segment may move its group, so the frame does not tell the segment.
    private static func isSelectedStandIn(_ segment: AccessibilityNode, in window: NSWindow?) -> Bool {
        let elements = Elements.read()
        return zip(elements.elements, elements.roots.flatMap { $0.flattened() }).contains { element, node in
            element.window === window && node.label == segment.label && node.identifier == segment.identifier
                && elements.standInSegments[ObjectIdentifier(element.object)] != nil && Elements.isSelected(element.object)
        }
    }

    static func makeStandInError(_ query: ElementQuery) -> MacUIError {
        .invalidInput(
            "The segment with \(query.description) has no frame of its own: only a single left click reaches it")
    }

    private static var wasLastClickOnPopUpButton = false

    static func press(at point: NSPoint, button: MouseButton = .left, count: Int = 1) throws {
        guard let window = VirtualMouse.topWindow(at: point) else { throw MacUIError.invalidInput("No window at that point") }
        try checkIsNotBehindModalDialog(window)
        try checkIsNotSharedSpellingControl(in: window, at: point)
        let hit = window.accessibilityHitTest(point) as? NSObject
        if let hit { try checkIsEnabled(hit) }
        wasLastClickOnPopUpButton = hit.map { Elements.node(of: $0).role == "AXPopUpButton" } ?? false
        capturedMenu = nil
        makeKey(window)
        try VirtualMouse.move(to: point)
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
        if button == .right { RowMenus.open(at: local, in: window) }
    }

    /// A modal dialog is the only window the app hears until it is answered; `window` is what the action is for, nil
    /// for the menu bar.
    static func checkIsNotBehindModalDialog(_ window: NSWindow?) throws {
        guard let dialog = NSApp.modalWindow, window !== dialog else { return }
        throw makeModalDialogError()
    }

    private static func makeModalDialogError() -> MacUIError {
        .invalidInput("A dialog is open and waits for an answer: click one of its buttons")
    }

    /// A click on such a control would do nothing, because its action is replaced; this tells the caller why.
    private static func checkIsNotSharedSpellingControl(in window: NSWindow, at point: NSPoint) throws {
        try checkIsNotSharedSpellingControl(window.contentView?.superview?.hitTest(window.convertPoint(fromScreen: point)))
    }

    /// `hit` is the view that the click or the key goes to.
    private static func checkIsNotSharedSpellingControl(_ hit: NSView?) throws {
        guard let control = sequence(first: hit, next: { $0?.superview }).lazy.compactMap({ $0 as? NSControl }).first,
            let action = control.action, sharedSpellingActions.contains(NSStringFromSelector(action))
        else { return }
        throw MacUIError.refused("This control changes something outside the copy; it is not available in a live app")
    }

    static func checkIsEnabled(_ object: NSObject) throws {
        let node = Elements.node(of: object)
        guard !node.isDisabledControl else {
            let name = node.identifier ?? node.label ?? node.role
            throw MacUIError.invalidInput("\(name.debugDescription) is disabled")
        }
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
                // A Mac Catalyst app takes a posted key's release too late, and repeats the key: its text fields are
                // given the text as a phone's keyboard gives it, and nothing is posted.
                if UIKitApp.isCurrentProcess {
                    if UIKitApp.insert(String(character), in: server.keyWindow) { continue }
                    unreportedFailures.append("\(UIKitApp.makeNoFieldError()). The rest of the text was not typed")
                    return done()
                }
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

    private static func send(
        _ key: Key, _ modifiers: [Modifier], holdsFunction: Bool, _ done: @escaping (Error?) -> Void
    ) throws {
        // While a menu is open it gets the keys, not the window behind it; a shortcut still goes to the app.
        if let menu = capturedMenu, !modifiers.contains(.cmd) { return try press(key, inOpen: menu, done) }
        // Space presses the control with the keyboard focus, as a click does.
        if key.name == "space" { try checkIsNotSharedSpellingControl(server.keyWindow?.firstResponder as? NSView) }
        var flags = flags(of: modifiers)
        if holdsFunction { flags.insert(.function) }
        if ["up", "down", "left", "right"].contains(key.name) { flags.formUnion([.numericPad, .function]) }
        let plain = namedKeyCharacters[key.name] ?? key.name
        // A menu matches its key equivalent against the unshifted letter and the shift flag.
        let isShiftedText = flags.contains(.shift) && !flags.contains(.command)
        // A keyboard types a character of its own for Shift-Tab, and only that one moves the focus back.
        let isBackTab = key.name == "tab" && flags.contains(.shift)
        let characters = isBackTab ? "\u{19}"
            : isShiftedText ? KeyChord.shiftedPunctuation[plain] ?? plain.uppercased() : plain
        if UIKitApp.isCurrentProcess,
            try UIKitApp.takesKey(key.name, typing: characters, modifiers, in: server.keyWindow) { return done(nil) }
        if flags.contains(.command) || flags.contains(.control) || holdsFunction {
            // A real key equivalent validates the menu first; a background app's menus can be stale.
            for menu in NSApp.mainMenu?.items.compactMap(\.submenu) ?? [] { server.refresh(menu) }
        }
        let events = server.makeKeyEvents(
            characters, code: key.macKeyCode, modifiers: flags, composesWithDeadKey: true)
        // The keyboard layout gives a shortcut's event its characters, which need not be the ones named here.
        if let event = events.first {
            let typed = chord(event.charactersIgnoringModifiers ?? "", flags)
            try checkStaysInApp(typed, flags)
            if flags.contains(.command) || flags.contains(.control) || holdsFunction {
                try checkIsNotHeldBackByModalDialog(typed)
            }
        }
        events.forEach(server.post)
        done(nil)
    }

    private static func chord(_ key: String, _ flags: NSEvent.ModifierFlags) -> KeyChord {
        let held = Modifier.allCases.filter { flags.rawValue & UInt($0.eventFlagMask) != 0 }
        return KeyChord(key: key, modifiers: Set(held))
    }

    /// The item of `menu` or of its submenus whose key equivalent is this chord.
    private static func findItem(withShortcut typed: KeyChord, in menu: NSMenu) -> NSMenuItem? {
        for item in menu.items {
            if !item.keyEquivalent.isEmpty, chord(item.keyEquivalent, item.keyEquivalentModifierMask) == typed {
                return item
            }
            if let found = item.submenu.flatMap({ findItem(withShortcut: typed, in: $0) }) { return found }
        }
        return nil
    }

    /// Refuses what would put a window of another process, or a menu, on the desktop.
    private static func checkStaysInApp(_ typed: KeyChord, _ flags: NSEvent.ModifierFlags) throws {
        guard !typed.opensSystemWindow else {
            throw MacUIError.refused("This shortcut opens a system window; it is not allowed in a live app")
        }
        guard !typed.opensHelpSearch else {
            throw MacUIError.refused("shift-cmd-slash opens the Help menu; it is not allowed in a live app")
        }
        // A service is another process, and its key equivalent would run it without its menu item being chosen.
        guard flags.contains(.command) || flags.contains(.control), let servicesMenu = NSApp.servicesMenu else { return }
        server.refresh(servicesMenu)
        if let service = findItem(withShortcut: typed, in: servicesMenu) { try checkStaysHidden(service) }
    }

    /// The menu actions that AppKit leaves to the text of a modal dialog.
    private static let textEditingActions: Set<String> = [
        "cut:", "copy:", "paste:", "pasteAsPlainText:", "delete:", "selectAll:", "undo:", "redo:",
    ]

    /// While a modal dialog is open, a menu's shortcut does nothing unless it edits the dialog's text. A chord that no
    /// menu item has goes to the dialog.
    private static func checkIsNotHeldBackByModalDialog(_ typed: KeyChord) throws {
        guard NSApp.modalWindow != nil, let menu = NSApp.mainMenu, let item = findItem(withShortcut: typed, in: menu),
            !textEditingActions.contains(item.action.map(NSStringFromSelector) ?? ""),
            // A panel takes its own "Go to Folder" ahead of the menu bar.
            !(NSApp.modalWindow?.delegate is PanelStandIn && typed == KeyChord(key: "g", modifiers: [.cmd, .shift]))
        else { return }
        throw makeModalDialogError()
    }

    // MARK: menus

    /// What the open menu does with a key: the arrows move its highlight (see `MenuArrows`), Return and Space choose
    /// the highlighted item or open its submenu, and Escape closes the menu.
    private static func press(_ key: Key, inOpen menu: NSMenu, _ done: @escaping (Error?) -> Void) throws {
        func submenu(after path: some Sequence<Int>) -> NSMenu? {
            path.reduce(menu as NSMenu?) { menu, index in menu?.items[index].submenu }
        }
        func choosableItems(after path: [Int]) -> [Int] {
            guard !path.contains(MenuArrows.noItem), let menu = submenu(after: path) else { return [] }
            server.refresh(menu)
            return menu.items.indices.filter { menu.items[$0].canBeHighlighted }
        }
        let path = highlightedMenuPath.isEmpty ? startingPath(in: menu) : highlightedMenuPath
        switch key.name {
        case "escape": capturedMenu = nil
        case "up", "down", "left", "right":
            try highlight(MenuArrows.path(after: key.name, from: path, choosableItems: choosableItems), after: path, in: menu)
        case "return", "space":
            guard let index = path.last, index != MenuArrows.noItem, let current = submenu(after: path.dropLast()) else {
                throw makeOpenMenuError(key.name)
            }
            guard current.items[index].submenu == nil else {
                try highlight(MenuArrows.path(after: "right", from: path, choosableItems: choosableItems), after: path, in: menu)
                return done(nil)
            }
            return try choose(current.items[index], in: current, done)
        default: throw makeOpenMenuError(key.name)
        }
        done(nil)
    }

    /// A key that enters a submenu is refused where a click on its item would be.
    private static func highlight(_ new: [Int], after old: [Int], in menu: NSMenu) throws {
        if new.count > old.count {
            let opener = old.dropLast().reduce(menu as NSMenu?) { $0?.items[$1].submenu }
            if let item = old.last.flatMap({ opener?.items[$0] }) { try checkStaysHidden(item) }
        }
        highlightedMenuPath = new
    }

    /// A pop-up button's menu opens with its selected item highlighted. Any other menu opens with nothing highlighted,
    /// also when it has a checked item. SwiftUI's pop-up picker is no `NSPopUpButton`, so the role of what was
    /// clicked tells them apart.
    private static func startingPath(in menu: NSMenu) -> [Int] {
        guard wasLastClickOnPopUpButton, let index = menu.items.firstIndex(where: { $0.state == .on }) else { return [] }
        return [index]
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
        // A Mac Catalyst app's AutoFill items share their action with the app's own, so their identifiers tell them.
        let identifier = item.identifier?.rawValue ?? ""
        guard identifier != "com.apple.menu.autofill", !identifier.hasPrefix("com.apple.action.insert.") else { return false }
        guard let action = item.action.map(NSStringFromSelector) else { return true }
        return !desktopChangingActions.contains(action) && !otherProcessActions.contains(action)
            && !sharedSpellingActions.contains(action) && !choosesNoSpellingLanguage(item)
    }

    /// Choosing such an item would change what the owner of the desktop sees or hears, or nothing at all would
    /// happen where the action is replaced; this tells the caller why.
    static func checkStaysHidden(_ item: NSMenuItem) throws {
        guard !isAvailable(item) else { return }
        throw MacUIError.refused("\(item.title.debugDescription) is not available in a live app")
    }

    static func findItem(_ title: String, in menu: NSMenu) throws -> NSMenuItem {
        guard let item = menu.items.first(where: { $0.title == title || $0.submenu?.title == title }) else {
            let titles = menu.items.filter { !$0.isSeparatorItem && !$0.isHidden }.map { $0.submenu?.title ?? $0.title }
            throw MacUIError.invalidInput("No menu item \(title.debugDescription) among: \(titles.joined(separator: ", "))")
        }
        return item
    }

    /// The menu that `path` leads to from `root`, or else in the menu bar, brought up to date; with an empty path,
    /// that menu itself.
    static func findMenu(_ path: some Sequence<String>, in root: NSMenu? = nil) throws -> NSMenu {
        guard var menu = root ?? NSApp.mainMenu else { throw MacUIError.invalidInput("The app has no menu bar") }
        for title in path {
            // A menu may hold a plain or hidden item of the same title before the submenu.
            let namesake = menu.items.first { !$0.isHidden && ($0.title == title || $0.submenu?.title == title) && $0.hasSubmenu }
            guard let submenu = try namesake?.submenu ?? findItem(title, in: menu).submenu else {
                throw MacUIError.invalidInput("\(title) has no submenu")
            }
            server.refresh(submenu)
            menu = submenu
        }
        return menu
    }

    private static func choose(_ path: [String], _ done: @escaping (Error?) -> Void) throws {
        guard let title = path.last else { return done(nil) }
        let open = openMenu(holding: path)
        let menu = try findMenu(path.dropLast(), in: open)
        let item = try findItem(title, in: menu)
        guard item.submenu == nil else { throw MacUIError.invalidInput("\(title) is a submenu; name an item in it") }
        // An open menu's item is chosen as a click on it, also while a dialog is open.
        if open == nil { try checkIsNotBehindModalDialog(nil) }
        try choose(item, in: menu, done)
    }

    static func makeDisabledItemError(_ title: String) -> MacUIError {
        .invalidInput("Menu item \(title.debugDescription) is disabled")
    }

    /// Closes the open menu and chooses the item of `menu`. The action runs on a later turn of the run loop: it may
    /// run a modal alert or save panel. As in AppKit, the menu's delegate hears that it closed before that, and the
    /// chosen item's action is still sent when the delegate then takes the item out of the menu.
    private static func choose(_ item: NSMenuItem, in menu: NSMenu, _ done: @escaping (Error?) -> Void) throws {
        guard item.isEnabled, !item.isHidden else { throw makeDisabledItemError(item.title) }
        try checkStaysHidden(item)
        try checkIsReachable(item)
        capturedMenu = nil
        server.after(0) {
            runUntilReturnOrNestedLoop({
                if let index = menu.items.firstIndex(of: item) {
                    menu.performActionForItem(at: index)
                } else if let action = item.action {
                    NSApp.sendAction(action, to: item.target, from: item)
                }
                return nil
            }, done)
        }
    }
}
