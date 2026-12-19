import AppKit
import Foundation
import UICore
import XCDriverCore
import XCTest

/// Runs one request's command on the app under test and turns whatever it throws into a response. A command is
/// macui's own argument list, parsed and validated by `MacUICommandLine` before anything else, or a drag, which macui
/// cannot do. The checks come in macui's order: identity, then the window part of the point check, then the action.
@MainActor
struct DriverCommandRunner {
    private static let notificationCenterBundleId = "com.apple.notificationcenterui"
    private static let menuItemWaitSeconds = 2.0
    private static let windowWaitSeconds = 2.0
    private static let resizeCornerInsetInPoints = 2.0
    private static let resizeHoldSeconds = 1.0
    private static let maxResizeDrags = 3
    private static let dragPressSeconds = 0.5
    private static let dragVelocityInPointsPerSecond = 100.0

    let requestID: String
    let expected: ExpectedTarget

    static func respond(to request: DriverRequest) -> DriverResponse {
        do {
            switch request.command {
            case .hello:
                return DriverResponse(id: request.id)
            case .macui(let arguments):
                guard case .targetBound(let target, let action) = try MacUICommandLine.parse(arguments) else {
                    throw unservedCommand(arguments.first ?? "")
                }
                return try serve(request.id, target) { runner, app in try runner.perform(action, on: app) }
            case .drag(let drag):
                let target = ExpectedTarget(pid: drag.pid, bundleID: drag.bundleID, appPath: drag.appPath)
                return try serve(request.id, target) { runner, app in
                    try runner.drag(drag, in: app)
                    return DriverResponse(id: request.id)
                }
            }
        } catch {
            return DriverResponse(id: request.id, error: error)
        }
    }

    /// Checks that `target` is the process it was named as, then hands `act` a runner for its app.
    private static func serve(
        _ requestID: String, _ target: ExpectedTarget, _ act: (DriverCommandRunner, XCUIApplication) throws -> DriverResponse
    ) throws -> DriverResponse {
        let appURL = URL(filePath: target.appPath)
        let expected = ExpectedTarget(
            pid: target.pid, bundleID: target.bundleID, appPath: appURL.resolvingSymlinksInPath().path)
        try TargetGuard.checkIdentity(of: observeProcess(pid: target.pid), expected: expected)
        return try act(DriverCommandRunner(requestID: requestID, expected: expected), XCUIApplication(url: appURL))
    }

    private static func unservedCommand(_ name: String) -> MacUIError {
        .usage("The XCTest driver does not serve \"\(name)\"")
    }

    private func perform(_ action: TargetAction, on app: XCUIApplication) throws -> DriverResponse {
        switch action {
        case .terminate:
            throw Self.unservedCommand("terminate")
        case .capture:
            let area = try requireCaptureArea().bounds
            return DriverResponse(id: requestID, window: area, pngBase64: try Self.screenPNG(cropTo: area).base64EncodedString())
        case .tree(let maxDepth):
            let root = try Self.node(from: try app.snapshot()).truncated(toDepth: maxDepth)
            let area = CaptureArea.find(of: expected, in: Self.onScreenWindows(), screens: Self.screenFrames())
            return DriverResponse(id: requestID, window: area?.bounds, tree: [root] + popoverTrees(of: app, outside: root, maxDepth: maxDepth))
        case .press(let query):
            try press(query, in: app)
        case .click(let windowPoint):
            try click(in: app, atScreenPoint: try screenPoint(forWindowPoint: windowPoint))
        case .type(let textFilePath):
            app.typeText(try String(contentsOfFile: textFilePath, encoding: .utf8))
        case .key(let key, let modifiers):
            app.typeKey(Self.keyboardKey(named: key.name), modifierFlags: Self.flags(of: modifiers))
        case .scroll(let direction, let amount, let windowPoint):
            try scroll(in: app, direction: direction, amount: amount, windowPoint: windowPoint)
        case .menu(let items):
            try selectMenuItem(in: app, titles: items)
        case .resize(let width, let height):
            try resizeWindow(of: app, to: Size(width: Double(width), height: Double(height)))
        }
        return DriverResponse(id: requestID)
    }

    // MARK: Identity and windows

    private static func observeProcess(pid: Int32) -> ObservedProcess? {
        guard let application = NSRunningApplication(processIdentifier: pid), !application.isTerminated else {
            return nil
        }
        return ObservedProcess(
            pid: pid,
            bundleID: application.bundleIdentifier,
            executablePath: application.executableURL?.resolvingSymlinksInPath().path)
    }

    private static func windowListEntries() -> [[String: Any]] {
        let options: CGWindowListOption = [.optionOnScreenOnly]
        return CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
    }

    /// The on-screen windows of all apps, front to back.
    private static func onScreenWindows() -> [WindowInfo] {
        windowListEntries().compactMap { entry in
            guard let windowID = entry[kCGWindowNumber as String] as? UInt32,
                let ownerPID = entry[kCGWindowOwnerPID as String] as? Int32,
                let layer = entry[kCGWindowLayer as String] as? Int,
                let boundsEntry = entry[kCGWindowBounds as String] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: boundsEntry)
            else { return nil }
            return WindowInfo(
                windowID: windowID, ownerPID: ownerPID,
                ownerName: entry[kCGWindowOwnerName as String] as? String ?? "process \(ownerPID)",
                layer: layer, bounds: Frame(bounds))
        }
    }

    /// The on-screen windows of all apps, front to back, with their opacity, for the checks of a drag.
    private static func screenWindows() -> [ScreenWindow] {
        windowListEntries().compactMap { entry in
            guard let ownerPID = entry[kCGWindowOwnerPID as String] as? Int32,
                let layer = entry[kCGWindowLayer as String] as? Int,
                let alpha = entry[kCGWindowAlpha as String] as? Double,
                let boundsEntry = entry[kCGWindowBounds as String] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: boundsEntry)
            else { return nil }
            return ScreenWindow(
                ownerPID: ownerPID, ownerName: entry[kCGWindowOwnerName as String] as? String ?? "process \(ownerPID)",
                layer: layer, alpha: alpha, bounds: Frame(bounds))
        }
    }

    private static func notificationCenterPID() -> Int32? {
        NSRunningApplication.runningApplications(withBundleIdentifier: notificationCenterBundleId).first?.processIdentifier
    }

    /// The screens in the top left coordinates of window frames, whose origin is the top left of the main screen.
    private static func screenFrames() -> [Frame] {
        guard let mainScreenHeight = NSScreen.screens.first?.frame.height else { return [] }
        return NSScreen.screens.map {
            Frame(x: $0.frame.minX, y: mainScreenHeight - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height)
        }
    }

    private func requireCaptureArea() throws -> CaptureArea {
        guard let area = CaptureArea.find(of: expected, in: Self.onScreenWindows(), screens: Self.screenFrames()) else {
            throw MacUIError.refused("\(expected.displayName) has no window on screen")
        }
        return area
    }

    /// A PNG of the part of the main screen inside `area`, in points, at the screen's pixel density. XCUI has no
    /// screenshot of an area, and the screenshot of one window leaves out the popovers that stick out of it.
    private static func screenPNG(cropTo area: Frame) throws -> Data {
        let screen = mainScreenFrame()
        guard let image = XCUIScreen.main.screenshot().image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw MacUIError.internalFailure("XCUITest returned no screenshot of the screen")
        }
        let pixelsPerPoint = Double(image.width) / screen.width
        let pixelArea = CGRect(
            x: area.x * pixelsPerPoint, y: area.y * pixelsPerPoint, width: area.width * pixelsPerPoint,
            height: area.height * pixelsPerPoint)
        guard let cropped = image.cropping(to: pixelArea),
            let png = NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:])
        else {
            throw MacUIError.internalFailure("Cannot cut \(area) out of the screenshot of the screen")
        }
        return png
    }

    /// The popovers of the app that its snapshot does not hold, as extra roots, so the tree shows them.
    private func popoverTrees(of app: XCUIApplication, outside root: AccessibilityNode, maxDepth: Int) -> [AccessibilityNode] {
        let popoverRole = ElementRoles.role(of: .popover)
        let framesInTree = root.flattened().filter { $0.role == popoverRole }.map(\.frame)
        return app.popovers.allElementsBoundByIndex.compactMap { popover in
            guard let snapshot = try? popover.snapshot(), !framesInTree.contains(Frame(snapshot.frame)) else { return nil }
            return Self.node(from: snapshot).truncated(toDepth: maxDepth)
        }
    }

    // MARK: Points

    /// The screen point of a point of the screenshot's area, after the check that it lies on the app's window and
    /// under no banner.
    private func screenPoint(forWindowPoint windowPoint: Point) throws -> Point {
        let area = try requireCaptureArea().bounds
        let screenPoint = Point(x: area.x + windowPoint.x, y: area.y + windowPoint.y)
        try checkScreenPoint(screenPoint)
        return screenPoint
    }

    /// The point lies on the app's window, with no window of another app in front of it, and under no banner.
    private func checkScreenPoint(_ screenPoint: Point) throws {
        let windows = Self.onScreenWindows()
        try TargetGuard.checkPoint(screenPoint, windows: windows, expected: expected)
        try NotificationOverlay.checkPoint(screenPoint, bannerFrames: try bannerFrames(windows: windows))
    }

    /// Banners are inside Notification Center's overlay window, so their frames come from its accessibility snapshot.
    /// When that cannot be read the point is refused, since a banner would take the click.
    private func bannerFrames(windows: [WindowInfo]) throws -> [Frame] {
        let notificationCenter = XCUIApplication(bundleIdentifier: Self.notificationCenterBundleId)
        guard notificationCenter.state != .notRunning else { return [] }
        let snapshot: XCUIElementSnapshot
        do {
            snapshot = try notificationCenter.snapshot()
        } catch {
            throw MacUIError.refused("Cannot tell whether a notification banner is on screen: \(error)")
        }
        let snapshotWindows = snapshot.children.map { topLevel in
            NotificationWindowSnapshot(frame: Frame(topLevel.frame), elements: Self.flattenedElements(of: topLevel))
        }
        let notificationCenterPID = Self.notificationCenterPID()
        let notificationCenterWindows = windows.filter { $0.ownerPID == notificationCenterPID }
        return NotificationOverlay.bannerFrames(in: snapshotWindows, windows: notificationCenterWindows)
    }

    private static func flattenedElements(of snapshot: XCUIElementSnapshot) -> [NotificationElement] {
        let element = NotificationElement(label: snapshot.label, frame: Frame(snapshot.frame))
        return [element] + snapshot.children.flatMap { flattenedElements(of: $0) }
    }

    private func click(in app: XCUIApplication, atScreenPoint screenPoint: Point) throws {
        try windowCoordinate(in: app, atScreenPoint: screenPoint).click()
    }

    /// A coordinate on the app's first window that lands on `screenPoint`.
    private func windowCoordinate(in app: XCUIApplication, atScreenPoint screenPoint: Point) throws -> XCUICoordinate {
        let window = try firstWindow(of: app)
        let offset = CGVector(dx: screenPoint.x - window.frame.origin.x, dy: screenPoint.y - window.frame.origin.y)
        return window.coordinate(withNormalizedOffset: .zero).withOffset(offset)
    }

    /// XCUI records a test failure when it acts on an element that does not exist. The session keeps serving
    /// (`continueAfterFailure` is true), but the run would end failed, so existence is checked first.
    /// `waitForExistence` costs about a second even when the window is already there, so it only runs when `exists` says no.
    private func firstWindow(of app: XCUIApplication) throws -> XCUIElement {
        let window = app.windows.firstMatch
        guard window.exists || window.waitForExistence(timeout: Self.windowWaitSeconds) else {
            throw MacUIError.internalFailure("XCUITest cannot see a window of \(expected.displayName) (process \(expected.pid))")
        }
        return window
    }

    // MARK: Commands

    private static func node(from snapshot: XCUIElementSnapshot) -> AccessibilityNode {
        let role = ElementRoles.role(of: snapshot.elementType)
        let value = nonEmpty(snapshot.value.map { String(describing: $0) } ?? "")
        let label = AccessibilityNode.label(
            role: role, description: nonEmpty(snapshot.label), title: nonEmpty(snapshot.title), value: value)
        return AccessibilityNode(
            role: role, identifier: nonEmpty(snapshot.identifier), label: label, value: value,
            frame: Frame(snapshot.frame), enabled: snapshot.isEnabled, children: snapshot.children.map { node(from: $0) })
    }

    /// XCUI reports a missing text as the empty string.
    private static func nonEmpty(_ text: String) -> String? {
        text.isEmpty ? nil : text
    }

    /// Clicks the element's center.
    private func press(_ query: ElementQuery, in app: XCUIApplication) throws {
        try click(in: app, atScreenPoint: try checkedCenter(of: query, in: app))
    }

    /// The element's center, after the point check that `macui` makes before its fallback click.
    private func checkedCenter(of query: ElementQuery, in app: XCUIApplication) throws -> Point {
        let element = try query.findSingleMatch(in: [try Self.node(from: try app.snapshot())])
        let center = element.frame.center
        try checkScreenPoint(center)
        return center
    }

    private enum DragEnd: String {
        case source, target

        var optionPrefix: String { self == .source ? "from" : "to" }
    }

    /// Both ends and the path are checked before anything moves, and the ends again, with the window's frame, right
    /// before the gesture, so a window that moved in between never takes the drop.
    private func drag(_ drag: DriverDrag, in app: XCUIApplication) throws {
        let areaBounds = try requireCaptureArea().bounds
        let start = try checkedPoint(of: drag.from, as: .source, in: app)
        let end = try checkedPoint(of: drag.to, as: .target, in: app)
        try checkDragPath(from: start, to: end, holdSeconds: drag.holdSeconds)

        guard try requireCaptureArea().bounds == areaBounds else {
            throw MacUIError.refused("The window of \(expected.displayName) moved or was resized before the drag started")
        }
        try checkDragEnd(start, as: .source)
        try checkDragEnd(end, as: .target)
        let startCoordinate = try windowCoordinate(in: app, atScreenPoint: start)
        let endCoordinate = try windowCoordinate(in: app, atScreenPoint: end)
        // The click-then-drag gesture starts an AppKit drag session; press-then-drag never does, whatever its timing.
        let performDrag = {
            startCoordinate.click(
                forDuration: Self.dragPressSeconds, thenDragTo: endCoordinate,
                withVelocity: XCUIGestureVelocity(CGFloat(Self.dragVelocityInPointsPerSecond)),
                thenHoldForDuration: drag.holdSeconds)
        }
        if drag.modifiers.isEmpty {
            performDrag()
        } else {
            XCUIElement.perform(withKeyModifiers: Self.flags(of: drag.modifiers), block: performDrag)
        }
    }

    /// The screen point of a drag end, after the click checks and the checks for what a drop must not land on.
    private func checkedPoint(of endpoint: DragEndpoint, as end: DragEnd, in app: XCUIApplication) throws -> Point {
        try labelling(end) {
            let point: Point
            switch endpoint {
            case .windowPoint(let windowPoint): point = try screenPoint(forWindowPoint: windowPoint)
            case .elementIdentifier(let identifier): point = try checkedCenter(of: .identifier(identifier), in: app)
            case .elementLabel(let label): point = try checkedCenter(of: .label(label), in: app)
            }
            try checkNotOverOtherWindowOrEdge(point)
            return point
        }
    }

    private func checkDragEnd(_ point: Point, as end: DragEnd) throws {
        try labelling(end) {
            try checkScreenPoint(point)
            try checkNotOverOtherWindowOrEdge(point)
        }
    }

    /// The Dock, the menu bar and the floating panels of other apps are above the app's window and not covered by
    /// `checkScreenPoint`; an auto-hidden Dock or menu bar appears when the pointer reaches the screen edge.
    private func checkNotOverOtherWindowOrEdge(_ point: Point) throws {
        try DragGuard.checkNoOtherWindow(
            at: point, windows: Self.screenWindows(), appPID: expected.pid,
            notificationCenterPID: Self.notificationCenterPID())
        try DragGuard.checkAwayFromScreenEdge(point, screens: Self.screenFrames())
    }

    /// The pointer must not pass over another app's window, where it could spring-load or drop, and the drag must
    /// finish within `DragGuard.longestDragSeconds`.
    private func checkDragPath(from start: Point, to end: Point, holdSeconds: Double) throws {
        let windows = Self.screenWindows()
        let notificationCenterPID = Self.notificationCenterPID()
        for sample in DragGuard.pathSamples(from: start, to: end) {
            do {
                try DragGuard.checkNoOtherWindow(
                    at: sample, windows: windows, appPID: expected.pid, notificationCenterPID: notificationCenterPID)
            } catch let error as MacUIError {
                throw error.mappingMessage { "path: \($0)" }
            }
        }
        let distance = hypot(end.x - start.x, end.y - start.y)
        try DragGuard.checkDuration(seconds: Self.dragPressSeconds + distance / Self.dragVelocityInPointsPerSecond + holdSeconds)
    }

    /// Names the end in the message of a failure, and the options of the drag instead of `--id`.
    private func labelling<Value>(_ end: DragEnd, _ body: () throws -> Value) throws -> Value {
        do {
            return try body()
        } catch let error as MacUIError {
            throw error.mappingMessage {
                "\(end.rawValue): " + $0.replacingOccurrences(of: "--id", with: "--\(end.optionPrefix)-id")
            }
        }
    }

    private static func flags(of modifiers: [Modifier]) -> XCUIElement.KeyModifierFlags {
        var flags: XCUIElement.KeyModifierFlags = []
        for modifier in modifiers {
            switch modifier {
            case .cmd: flags.insert(.command)
            case .shift: flags.insert(.shift)
            case .option: flags.insert(.option)
            case .control: flags.insert(.control)
            }
        }
        return flags
    }

    private static func keyboardKey(named name: String) -> String {
        switch name {
        case "return": XCUIKeyboardKey.return.rawValue
        case "escape": XCUIKeyboardKey.escape.rawValue
        case "tab": XCUIKeyboardKey.tab.rawValue
        case "space": " "
        case "delete": XCUIKeyboardKey.delete.rawValue
        case "forward-delete": XCUIKeyboardKey.forwardDelete.rawValue
        case "up": XCUIKeyboardKey.upArrow.rawValue
        case "down": XCUIKeyboardKey.downArrow.rawValue
        case "left": XCUIKeyboardKey.leftArrow.rawValue
        case "right": XCUIKeyboardKey.rightArrow.rawValue
        case "home": XCUIKeyboardKey.home.rawValue
        case "end": XCUIKeyboardKey.end.rawValue
        case "page-up": XCUIKeyboardKey.pageUp.rawValue
        case "page-down": XCUIKeyboardKey.pageDown.rawValue
        case "equal": "="
        case "minus": "-"
        default: name
        }
    }

    /// Scrolls at the window point, or at the middle of the window without one.
    private func scroll(in app: XCUIApplication, direction: ScrollDirection, amount: Int, windowPoint: Point?) throws {
        let frame = try requireCaptureArea().bounds
        let target = try screenPoint(forWindowPoint: windowPoint ?? Point(x: frame.width / 2, y: frame.height / 2))
        let delta = ScrollDelta.delta(for: direction, amount: amount)
        try windowCoordinate(in: app, atScreenPoint: target).scroll(byDeltaX: delta.deltaX, deltaY: delta.deltaY)
    }

    private func selectMenuItem(in app: XCUIApplication, titles: [String]) throws {
        var scope: XCUIElementQuery = app.menuBars.menuBarItems
        for title in titles {
            let item = scope.matching(NSPredicate(format: "title == %@", title)).firstMatch
            guard item.waitForExistence(timeout: Self.menuItemWaitSeconds) else {
                throw MacUIError.invalidInput("No menu item titled \(title.debugDescription) in \(titles.joined(separator: " > "))")
            }
            item.click()
            scope = item.menus.menuItems
        }
    }

    /// Drags the bottom right corner of the window with a slow velocity, which is the only drag that resizes it. A drag
    /// lands a few points off, so it is repeated from the size it reached, at most `maxResizeDrags` times, and stops at
    /// the first drag that changes nothing. Each drag ends inside the main screen and takes at most
    /// `WindowResize.longestDragSeconds`, so a size the screen cannot hold fails well within the reply timeout.
    private func resizeWindow(of app: XCUIApplication, to requested: Size) throws {
        func size(of window: Frame) -> Size { Size(width: window.width, height: window.height) }
        var window = try requireCaptureArea().mainWindow.bounds
        for _ in 0..<Self.maxResizeDrags where !WindowResize.isReached(size(of: window), requested: requested) {
            let inset = Self.resizeCornerInsetInPoints
            let corner = Point(x: window.x + window.width - inset, y: window.y + window.height - inset)
            try checkScreenPoint(corner)
            let end = WindowResize.dragEnd(
                corner: corner, window: size(of: window), requested: requested, screen: Self.mainScreenFrame())
            let distance = hypot(end.x - corner.x, end.y - corner.y)
            let start = try windowCoordinate(in: app, atScreenPoint: corner)
            start.click(
                forDuration: Self.resizeHoldSeconds,
                thenDragTo: start.withOffset(CGVector(dx: end.x - corner.x, dy: end.y - corner.y)),
                withVelocity: XCUIGestureVelocity(CGFloat(WindowResize.dragVelocityInPointsPerSecond(distance: distance))),
                thenHoldForDuration: 0)
            let reached = try requireCaptureArea().mainWindow.bounds
            let madeProgress = WindowResize.madeProgress(from: size(of: window), to: size(of: reached))
            window = reached
            if !madeProgress { break }
        }
        try WindowResize.checkReached(size(of: window), requested: requested)
    }

    /// The screen with the menu bar, in the top left coordinates of window frames.
    private static func mainScreenFrame() -> Frame {
        let size = NSScreen.screens.first?.frame.size ?? .zero
        return Frame(x: 0, y: 0, width: size.width, height: size.height)
    }
}

extension MacUIError {
    fileprivate func mappingMessage(_ transform: (String) -> String) -> MacUIError {
        switch self {
        case .usage(let message): .usage(transform(message))
        case .invalidInput(let message): .invalidInput(transform(message))
        case .permissionMissing(let message): .permissionMissing(transform(message))
        case .internalFailure(let message): .internalFailure(transform(message))
        case .refused(let message): .refused(transform(message))
        }
    }
}

extension Frame {
    fileprivate init(_ rect: CGRect) {
        self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
    }
}
