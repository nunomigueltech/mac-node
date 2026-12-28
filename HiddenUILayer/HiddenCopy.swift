import AppKit
import LiveCopyCore
import UICore
import XCDriverCore
import XCTest

/// The harness names these keys in words; XCUITest takes the character.
private let keyNamesByCharacter = [
    ",": "comma", ".": "period", "=": "equal", "-": "minus", "/": "slash", "[": "left-bracket", "]": "right-bracket",
    ";": "semicolon", "'": "quote", "\\": "backslash", "`": "grave", " ": "space", "\r": "return", "\t": "tab",
]

// MARK: - the copy

/// One hidden copy, driven over its pipe.
final class HiddenCopy {
    private let process: SpawnedCopy
    private let pipe: LiveCopyPipe
    private let target: [String]
    private let log: URL
    private var canvasOrigin = CGPoint.zero
    /// The element clicked last: XCUITest lists an open menu under the control that opened it.
    private var menuOpener: HiddenElementNode?
    private var openBarMenu: String?
    /// The app answered a quit request with a dialog, so a click or a key may be the answer that quits it.
    private var isQuitAwaitingAnswer = false
    /// The test asked the app to quit and it did, cleanly. It then has no windows, and its end is no failure.
    private(set) var hasQuit = false
    private static let quitWaitSeconds: TimeInterval = 5
    private static let providedBytesLimit = 20_000_000
    /// A point on the menu bar, in the screen's top-left coordinates; the titles' own places are not in the copy's tree.
    private static let menuBarPoint = CGPoint(x: 300, y: 12)

    init(launchArguments: [String]) throws {
        let arguments = try CopyLaunch.arguments(forTestLaunch: launchArguments)
        guard let appPath = HiddenTestRun.environment[HiddenTestEnvironment.app],
            let harness = HiddenTestRun.environment[HiddenTestEnvironment.harness],
            let limitSeconds = HiddenTestRun.environment[HiddenTestEnvironment.limitSeconds].flatMap(Int.init)
        else { throw LiveCopyError("The test layer runs only under a hidden-ui job") }
        let info = NSDictionary(contentsOf: URL(filePath: appPath).appending(path: "Contents/Info.plist"))
        guard let bundleID = info?["CFBundleIdentifier"] as? String, bundleID.contains(".uitest-"),
            let executableName = info?["CFBundleExecutable"] as? String
        else { throw LiveCopyError("\(appPath) is not a copy that was prepared for a test") }

        // A test may launch the app more than once.
        let folder = HiddenTestRun.folder.appending(path: "copy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = CopyFiles(
            requestFIFO: folder.appending(path: "requests.fifo"), replyFile: folder.appending(path: "replies.jsonl"),
            harnessLog: folder.appending(path: "harness.log"))
        log = files.harnessLog
        let launch = CopyLaunch(
            executable: URL(filePath: appPath).appending(path: "Contents/MacOS/\(executableName)"), arguments: arguments,
            harness: URL(filePath: harness), limitSeconds: limitSeconds,
            drawsMenuStandIns: HiddenTestRun.environment[HiddenTestEnvironment.menuStandIns] != nil)
        process = try launch.startAndAwaitWindow(files: files) { print($0) }
        pipe = LiveCopyPipe(files: files)
        target = ["--pid", "\(process.processID)", "--bundle-id", bundleID, "--app-path", appPath]
        checkStaysHidden()
    }

    private func send(
        _ command: DriverCommand, text: String? = nil, file: StaticString = #filePath, line: UInt = #line
    ) -> DriverResponse? {
        do {
            return try pipe.exchange(command, text: text, timeoutSeconds: 20)
        } catch {
            fail(with: error, file: file, line: line)
            return nil
        }
    }

    private func fail(with error: any Error, file: StaticString = #filePath, line: UInt = #line) {
        XCTFail("\(error) | exit: \(process.findExit() ?? "running") | \(CopyLaunch.tail(of: log))", file: file, line: line)
    }

    private func macui(_ name: String, _ options: [String] = []) -> DriverCommand {
        .macui(arguments: [name] + target + options)
    }

    private func act(
        _ command: DriverCommand, text: String? = nil, file: StaticString, line: UInt
    ) {
        guard let response = send(command, text: text, file: file, line: line) else { return }
        if response.exitCode != 0 { XCTFail(response.message ?? "exit \(response.exitCode)", file: file, line: line) }
    }

    /// Sends a click or a key press, which is what may answer an app that asks something before it quits.
    private func actOnControl(_ command: DriverCommand, file: StaticString, line: UInt) {
        guard isQuitAwaitingAnswer else { return act(command, file: file, line: line) }
        sendThatMayQuit(command, file: file, line: line)
        // One answer may lead to the next dialog, as "Save" leads to a save panel.
        updateIsQuitAwaitingAnswer()
    }

    /// Sends the shortcut or the menu item that quits the app.
    private func quit(_ command: DriverCommand, file: StaticString, line: UInt) {
        // A dialog that is open already is not the quit's own question, so an app that ends now left it unanswered.
        let unanswered = findUnansweredDialog()
        sendThatMayQuit(command, file: file, line: line)
        if hasQuit, let unanswered {
            XCTFail("The app quit with \(unanswered) that nobody answered", file: file, line: line)
        }
        updateIsQuitAwaitingAnswer()
    }

    private func updateIsQuitAwaitingAnswer() {
        isQuitAwaitingAnswer = !hasQuit && isRunning && findUnansweredDialog() != nil
    }

    /// An app that ends cleanly while it answers has quit. Any other way for the app to end stays a failure.
    private func sendThatMayQuit(_ command: DriverCommand, file: StaticString, line: UInt) {
        // The app ends while it answers, so there may be no reply.
        let reply = Result { try pipe.exchange(command, timeoutSeconds: 20) }
        switch process.waitForExit(seconds: Self.quitWaitSeconds) {
        case "exit 0":
            hasQuit = true
            // A refusal, such as for a dialog that the copy cannot show, counts also when the app then quits.
            if case .success(let response) = reply, response.exitCode != 0 {
                XCTFail(response.message ?? "exit \(response.exitCode)", file: file, line: line)
            }
        case let exit?:
            XCTFail("The app ended (\(exit)) instead of quitting: \(CopyLaunch.tail(of: log))", file: file, line: line)
        case nil:
            // The app did not quit, for example because it asks something first.
            switch reply {
            case .success(let response) where response.exitCode == 0: break
            case .success(let response): XCTFail(response.message ?? "exit \(response.exitCode)", file: file, line: line)
            case .failure(let error): XCTFail("\(error)", file: file, line: line)
            }
        }
    }

    /// The alert or panel that still waits for an answer, in words, from a look at the tree.
    private func findUnansweredDialog() -> String? {
        let nodes = tree(withMenuBar: false)
        if nodes.contains(where: { $0.identifier == "save-panel" }) { return "a save panel" }
        if nodes.contains(where: { $0.identifier == "open-panel" }) { return "an open panel" }
        // An alert is listed as the sheet or dialog that its window is.
        guard let alert = nodes.indices.first(where: {
            [.sheet, .dialog].contains(nodes[$0].type) && nodes[$0].label == "alert"
        }) else { return nil }
        let texts = descendants(nodes, of: alert).map { nodes[$0] }.filter { $0.type == .staticText }
        let message = texts.map { $0.value.isEmpty ? $0.label : $0.value }.first { !$0.isEmpty } ?? ""
        return "an alert (\(message.debugDescription))"
    }

    static func isQuitShortcut(_ name: String, _ modifiers: XCUIElement.KeyModifierFlags) -> Bool {
        name == "q" && modifiers == .command
    }

    /// The Quit item of the app's own menu, the first one.
    static func isQuitItem(_ menuPath: [String]) -> Bool {
        menuPath.count == 2 && menuPath[1].hasPrefix("Quit ")
    }

    /// The findings of an audit of the copy, or nil when the audit failed, which fails the test.
    func audit(_ types: [String], file: StaticString, line: UInt) -> [AuditFinding]? {
        do {
            // The copy gives an audit 60 s.
            let response = try pipe.exchange(.audit(types: types), timeoutSeconds: 70)
            guard response.exitCode == 0, let findings = response.findings else {
                XCTFail(response.message ?? "The accessibility audit gave no result (exit \(response.exitCode))", file: file, line: line)
                return nil
            }
            for part in response.skipped ?? [] { print("The accessibility audit did not check \(part)") }
            return findings
        } catch {
            fail(with: error, file: file, line: line)
            return nil
        }
    }

    func tree(withMenuBar: Bool) -> [HiddenElementNode] {
        if hasQuit { return [] }
        guard let response = send(macui("tree", ["--max-depth", "50"])) else { return [] }
        if let problem = findTreeProblem(response) {
            XCTFail(problem)
            return []
        }
        guard let roots = response.tree, let facts = response.facts else { return [] }
        if let window = response.window { canvasOrigin = CGPoint(x: window.x, y: window.y) }
        var nodes = [HiddenElementNode(type: .application)]
        var menuRoot: Int?
        func add(_ source: AccessibilityNode) -> Int {
            let flatIndex = nodes.count(where: { $0.reference != nil })
            let fact = facts[flatIndex]
            let position = nodes.count
            let type = HiddenElementTypes.type(role: source.role, subrole: source.subrole)
            // XCUITest names the close button so; the copy's tree gives it no identifier.
            let identifier = source.subrole == "AXCloseButton" ? XCUIIdentifierCloseWindow : source.identifier ?? ""
            nodes.append(HiddenElementNode(
                type: type, identifier: identifier, label: source.label ?? "", title: fact.title,
                placeholder: fact.placeholder, value: source.value ?? "", enabled: source.enabled,
                selected: fact.selected, focused: fact.focused, hittable: fact.hittable,
                frame: CGRect(x: source.frame.x, y: source.frame.y, width: source.frame.width, height: source.frame.height),
                reference: ElementReference(index: flatIndex, node: source)))
            for child in source.children {
                let added = add(child)
                nodes[position].children.append(added)
            }
            return position
        }
        for root in roots {
            let position = add(root)
            if root.role == "AXMenu" { menuRoot = position } else { nodes[0].children.append(position) }
        }
        if let menuRoot {
            let opener = menuOpener.flatMap { opener in
                nodes.indices.first { nodes[$0].identifier == opener.identifier && nodes[$0].frame == opener.frame }
            }
            nodes[opener ?? 0].children.append(menuRoot)
        }
        if withMenuBar, menuRoot != nil {
            // While a menu is open the bar's menus cannot be listed; the bar itself, whose size tests read, is there.
            addBar(to: &nodes)
        } else if withMenuBar {
            // A failure leaves a test by an exception, which must not happen while `nodes` is open for writing.
            do { try addMenuBar(to: &nodes) } catch { fail(with: error) }
        }
        return nodes
    }

    /// The menu bar is not in the copy's tree. As in XCUITest, every menu's items are there, open or not.
    private func addMenuBar(to nodes: inout [HiddenElementNode]) throws {
        let bar = addBar(to: &nodes)
        for entry in try listMenu([]) {
            let item = nodes.count
            nodes.append(HiddenElementNode(type: .menuBarItem, label: entry.title, title: entry.title))
            nodes[bar].children.append(item)
            try addMenu(at: [entry.title], under: item, in: &nodes)
        }
    }

    @discardableResult
    private func addBar(to nodes: inout [HiddenElementNode]) -> Int {
        let bar = nodes.count
        let screenWidth = NSScreen.screens.first?.frame.width ?? 0
        nodes.append(HiddenElementNode(type: .menuBar, frame: CGRect(x: 0, y: 0, width: screenWidth, height: 24)))
        nodes[0].children.append(bar)
        return bar
    }

    /// As in XCUITest, an item that opens a menu has a menu element, and the menu's items are its children.
    private func addMenu(at path: [String], under parent: Int, in nodes: inout [HiddenElementNode]) throws {
        let menu = nodes.count
        nodes.append(HiddenElementNode(type: .menu))
        nodes[parent].children.append(menu)
        for child in try listMenu(path) {
            let item = nodes.count
            nodes[menu].children.append(item)
            nodes.append(HiddenElementNode(
                type: .menuItem, label: child.title, title: child.title, enabled: child.enabled,
                menuPath: path + [child.title]))
            // The system's own submenus (Services and the like) are not available in a copy.
            if child.hasSubmenu, child.available { try addMenu(at: path + [child.title], under: item, in: &nodes) }
        }
    }

    private func listMenu(_ path: [String]) throws -> [MenuEntry] {
        let response = try pipe.exchange(.menuList(path: path), timeoutSeconds: 20)
        guard response.exitCode == 0 else {
            let name = path.joined(separator: " > ")
            throw LiveCopyError("Menu \(name): \(response.message ?? "exit \(response.exitCode)")")
        }
        return response.menu ?? []
    }

    var processID: Int32 { process.processID }
    var isRunning: Bool { process.findExit() == nil }

    func click(at screenPoint: CGPoint, file: StaticString, line: UInt) {
        let point = Point(x: screenPoint.x - canvasOrigin.x, y: screenPoint.y - canvasOrigin.y)
        openBarMenu = nil
        menuOpener = nil
        actOnControl(.click(at: .windowPoint(point: point), button: .left, count: 1, modifiers: []), file: file, line: line)
    }

    /// True, with nothing clicked and no failure, when `mayHaveMoved` and the element is no longer where the tree
    /// showed it: the caller looks it up again.
    @discardableResult
    func click(
        _ node: HiddenElementNode, button: MouseButton = .left, file: StaticString, line: UInt, mayHaveMoved: Bool = false
    ) -> Bool {
        if node.type == .menuBarItem {
            // The real pointer travels to the menu bar, and the app sees it cross its window on the way.
            hover(Self.menuBarPoint, file: file, line: line)
            openBarMenu = node.title
            return false
        }
        // A menu bar submenu's items are in the tree already; choosing one of them is the next click. In an open menu
        // the click reaches the copy, which opens the submenu.
        if node.type == .menuItem, !node.children.isEmpty, node.reference == nil { return false }
        if !node.menuPath.isEmpty {
            openBarMenu = nil
            let choice = macui("menu", node.menuPath.flatMap { ["--item", $0] })
            if Self.isQuitItem(node.menuPath) { quit(choice, file: file, line: line) }
            else { act(choice, file: file, line: line) }
            return false
        }
        guard let element = node.reference else {
            XCTFail("Cannot click \(node.description)", file: file, line: line)
            return false
        }
        openBarMenu = nil
        if node.type != .menuItem { menuOpener = node }
        let click = DriverCommand.clickElement(element: element, button: button)
        if isQuitAwaitingAnswer {
            actOnControl(click, file: file, line: line)
            return false
        }
        guard let response = send(click, file: file, line: line) else { return false }
        if response.exitCode == 0 { return false }
        if mayHaveMoved, response.message == ElementReference.movedMessage { return true }
        XCTFail("click \(node.description): \(response.message ?? "")", file: file, line: line)
        return false
    }

    func scroll(at screenPoint: CGPoint, deltaX: CGFloat, deltaY: CGFloat, file: StaticString, line: UInt) {
        let at = ["--x", "\(Int(screenPoint.x - canvasOrigin.x))", "--y", "\(Int(screenPoint.y - canvasOrigin.y))"]
        for move in ScrollDelta.moves(deltaX: deltaX, deltaY: deltaY) {
            var steps = move.amount
            while steps > 0 {
                let amount = min(steps, 20)
                let options = ["--direction", move.direction.rawValue] + at + ["--amount", "\(amount)"]
                guard let response = send(macui("scroll", options), file: file, line: line) else { return }
                if response.exitCode != 0 {
                    // XCUITest does not fail a scroll at the end of the content; the assertions after it tell.
                    guard response.message?.hasPrefix("No scroll view at that point scrolled") == true else {
                        return XCTFail(response.message ?? "scroll", file: file, line: line)
                    }
                    print(response.message ?? "")
                    break
                }
                steps -= amount
            }
        }
    }

    func hover(_ node: HiddenElementNode, file: StaticString, line: UInt) {
        guard node.type == .menuItem else {
            return hover(CGPoint(x: node.frame.midX, y: node.frame.midY), file: file, line: line)
        }
        // The menu bar's menus are never open in the copy, and an open menu's items have no place to point at.
        if node.reference != nil { act(.hover(at: .elementLabel(label: node.label)), file: file, line: line) }
    }

    func hover(_ screenPoint: CGPoint, file: StaticString, line: UInt) {
        let point = Point(x: screenPoint.x - canvasOrigin.x, y: screenPoint.y - canvasOrigin.y)
        act(.hover(at: .windowPoint(point: point)), file: file, line: line)
    }

    func drag(from: CGPoint, to: CGPoint, file: StaticString, line: UInt) {
        func end(_ screenPoint: CGPoint) -> DragEndpoint {
            .windowPoint(point: Point(x: screenPoint.x - canvasOrigin.x, y: screenPoint.y - canvasOrigin.y))
        }
        let drag = DriverDrag(
            pid: process.processID, bundleID: target[3], appPath: target[5], from: end(from), to: end(to), modifiers: [],
            holdSeconds: DriverDrag.defaultHoldSeconds)
        act(.drag(drag: drag), file: file, line: line)
    }

    func type(_ text: String, file: StaticString, line: UInt) {
        if openBarMenu != nil { return HiddenTestRun.failUnsupported("typing while a menu bar menu is open", file: file, line: line) }
        provideFiles(namedBy: text.trimmingCharacters(in: .newlines), file: file, line: line)
        act(macui("type", ["--text-file", "/unused"]), text: text.replacingOccurrences(of: "\r", with: "\n"), file: file, line: line)
    }

    /// The copy cannot read the files that a test writes, and no panel grants it one. So when a test types the path of
    /// a file or folder that it made in its temporary folder, the copy gets the bytes first, for its open panel to find.
    private func provideFiles(namedBy path: String, file: StaticString, line: UInt) {
        guard path.hasPrefix("/"), isMadeByThisTest(URL(filePath: path)) else { return }
        var total = 0
        let inside = FileManager.default.enumerator(atPath: path)?.compactMap { $0 as? String }.map { "\(path)/\($0)" }
        for source in [path] + (inside ?? []) {
            let attributes = try? FileManager.default.attributesOfItem(atPath: source)
            var bytes: Data?
            // A link is left out: it may lead out of the test's folder.
            switch attributes?[.type] as? FileAttributeType {
            case .typeDirectory?: bytes = nil
            case .typeRegular?:
                total += attributes?[.size] as? Int ?? 0
                guard total <= Self.providedBytesLimit, let contents = FileManager.default.contents(atPath: source) else {
                    return XCTFail("Cannot give the copy the files of \(path): \(source)", file: file, line: line)
                }
                bytes = contents
            default: continue
            }
            act(.provideFile(path: source), text: bytes?.base64EncodedString(), file: file, line: line)
        }
    }

    /// The temporary folder is the user's, shared with everything else it runs, mac-node's own jobs among it.
    private func isMadeByThisTest(_ url: URL) -> Bool {
        PanelFiles.isOwnTemporaryEntry(
            holding: url, in: FileManager.default.temporaryDirectory, testStart: HiddenTestRun.testStart)
    }

    func key(_ character: String, _ modifiers: XCUIElement.KeyModifierFlags, file: StaticString, line: UInt) {
        // "+" is Shift with the "=" key.
        let name = character == "+" ? "equal" : keyNamesByCharacter[character] ?? character
        let modifiers = character == "+" ? modifiers.union(.shift) : modifiers
        // The menu bar's menu is open only here, so Escape closes it without reaching the app.
        if openBarMenu != nil {
            if name == "escape" { return openBarMenu = nil }
            guard Self.reachesAppPastOpenBarMenu(modifiers) else {
                return HiddenTestRun.failUnsupported("this key while a menu bar menu is open", file: file, line: line)
            }
        }
        openBarMenu = nil
        // The copy refuses the shortcuts with the Function key that it cannot send.
        let held = modifiers.names + (modifiers.contains(.function) ? ["fn"] : [])
        let press = macui("key", ["--key", name] + held.flatMap { ["--modifier", $0] })
        if Self.isQuitShortcut(name, modifiers) { return quit(press, file: file, line: line) }
        actOnControl(press, file: file, line: line)
    }

    /// The layer's open menu bar menu is not open in the app, so only a shortcut does there what it would do.
    static func reachesAppPastOpenBarMenu(_ modifiers: XCUIElement.KeyModifierFlags) -> Bool {
        modifiers.contains(.command)
    }

    /// The copy's picture and the part of the screen it shows, or nil where it has no window to draw. Any other
    /// refusal fails the test: the answer may be the only one that tells of a dialog the app asked for.
    func picture() -> (png: Data, canvas: CGRect)? {
        guard let response = send(macui("capture", ["--output", "/unused"])) else { return nil }
        if response.exitCode != 0, response.message?.contains(DriverWire.noWindowMessage) != true {
            XCTFail(response.message ?? "exit \(response.exitCode)")
        }
        guard let png = response.pngBase64.flatMap({ Data(base64Encoded: $0) }), let window = response.window else {
            return nil
        }
        return (png, CGRect(x: window.x, y: window.y, width: window.width, height: window.height))
    }

    /// A second look, beside the harness's own watchdog: no window of the copy on screen with any opacity, and the
    /// copy is not in front. Stops the whole run otherwise.
    private func checkStaysHidden() {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let visible = windows.filter {
            $0[kCGWindowOwnerPID as String] as? Int32 == process.processID && ($0[kCGWindowAlpha as String] as? Double ?? 1) > 0
        }
        let isFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == process.processID
        guard !visible.isEmpty || isFrontmost || process.findExit() == "exit 97" else { return }
        HiddenTestRun.wasCopyVisible = true
        process.stop { print($0) }
        XCTFail("A hidden copy was visible or frontmost: windows=\(visible.count) frontmost=\(isFrontmost)")
    }

    /// Ends the copy as the test ends or launches again. An alert or panel that nobody answered fails the test.
    func finish() {
        // It answers also when no window is left, which a picture does not.
        if !hasQuit, isRunning, let unanswered = findUnansweredDialog() {
            XCTFail("The test ended with \(unanswered) that nobody answered")
        }
        terminate()
    }

    /// Ends the copy without telling the app, as XCUITest's `terminate()` does, and keeps its last picture, which the
    /// job returns for a failed test. An app that ended before that without being asked to quit, after the test's last
    /// look at it, fails the test.
    func terminate() {
        checkStaysHidden()
        if !hasQuit {
            // A last look, which fails for a dialog that the app asked for since the test's last one.
            if isRunning, let png = picture()?.png {
                try? png.write(to: HiddenTestRun.folder.appending(path: HiddenTestReport.pictureFileName))
            }
            if let exit = process.findExit() {
                XCTFail("The app ended by itself (\(exit)) before the test stopped it: \(CopyLaunch.tail(of: log))")
            }
        }
        print(CopyLaunch.tail(of: log))
        process.stop { print($0) }
    }
}
