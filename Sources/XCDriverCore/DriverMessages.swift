import Foundation
import UICore

/// The names `mac-run` and the driver agree on: the files in the driver's folder and the environment variables the
/// driver is started with.
public enum DriverWire {
    public static let requestFileName = "request.json"
    public static let stopFileName = "stop"
    public static let directoryVariable = "MACNODE_XCDRIVER_DIR"
    public static let maxSecondsVariable = "MACNODE_XCDRIVER_MAX_SECONDS"
    /// What a hidden copy answers when it has no window to show or act on.
    public static let noWindowMessage =
        "The app has no open window (cmd-W closes it). Reopen it from the Window menu with menu_select, "
        + "for Carrel Writer: [\"Window\", \"Carrel Writer\"]"
    /// The answer to a request whose command this driver cannot read.
    public static let unknownCommandMessage =
        "Unknown command; this session's XCTest driver is older than mac-run: end the session and start a new one."
}

/// What the driver is asked: to answer `hello`, to run one command of macui's own argument list, the command's
/// name first, then the target options and the command's options, as `macui` takes them, or to drag, which `macui`
/// cannot do. The harness of a live session alone also clicks with another button, twice or with modifier keys, hovers and
/// lists menus, gives a copy the files a test names, audits its accessibility and sets its system look.
public enum DriverCommand: Equatable, Codable, Sendable {
    case hello
    case macui(arguments: [String])
    case drag(drag: DriverDrag)
    case click(at: DragEndpoint, button: MouseButton, count: Int, modifiers: [Modifier])
    case hover(at: DragEndpoint)
    /// A click on an element of the last `tree`; refused when what is at its place is no longer that element.
    case clickElement(element: ElementReference, button: MouseButton)
    /// The items of the menu bar's menu named by `path`; with an empty path, of the open menu, or the bar's titles.
    case menuList(path: [String])
    /// The bytes, base64 in the request's text, of a file that a test keeps where the copy cannot read it, for the
    /// copy's open panel to find under the same path.
    case provideFile(path: String)
    /// Apple's accessibility audit of the copy, for the audit types of these names.
    case audit(types: [String])
    /// The look the copy of a live session sees as the system's.
    case appearance(mode: AppearanceMode)
    /// Ends the app as its Quit item does, so that what it saves on quitting is saved.
    case quit
}

/// A light or dark look, of an iOS simulator or of what a live app's copy sees as the system's.
public enum AppearanceMode: String, Codable, Sendable, CaseIterable {
    case light
    case dark
}

public enum MouseButton: String, CaseIterable, Codable, Sendable {
    case left, right
}

/// An element of a `tree` answer: where it is in the flattened tree, and what tells it from a neighbour. A menu
/// item has no frame, so the frame alone does not.
public struct ElementReference: Equatable, Codable, Sendable {
    public var index: Int
    public var frame: Frame
    public var role: String
    public var identifier: String?
    public var label: String?

    /// How a click on an element is refused when the element is not where the tree showed it.
    public static let movedMessage = "The element moved or left since the tree was read"

    public init(index: Int, node: AccessibilityNode) {
        self.index = index
        frame = node.frame
        role = node.role
        identifier = node.identifier
        label = node.label
    }
}

/// One item of a menu, as `menuList` answers it.
public struct MenuEntry: Equatable, Codable, Sendable {
    public var title: String
    public var enabled: Bool
    public var checked: Bool
    /// The keys as the menu shows them, for example "⇧⌘F".
    public var shortcut: String?
    public var hasSubmenu: Bool
    /// False for an item that a live session refuses to choose.
    public var available: Bool

    public init(title: String, enabled: Bool, checked: Bool, shortcut: String?, hasSubmenu: Bool, available: Bool) {
        self.title = title
        self.enabled = enabled
        self.checked = checked
        self.shortcut = shortcut
        self.hasSubmenu = hasSubmenu
        self.available = available
    }
}

/// One end of a drag: an element, which the driver resolves to its center, or a point in window points.
public enum DragEndpoint: Equatable, Codable, Sendable {
    case elementIdentifier(identifier: String)
    case elementLabel(label: String)
    case windowPoint(point: Point)
}

extension Modifier: Codable {}

/// A drag on the app of the session. The app is named as it is in `macui`'s `--pid --bundle-id --app-path`, and the
/// driver checks its identity and both end points before the gesture.
public struct DriverDrag: Equatable, Codable, Sendable {
    public static let holdSecondsRange = 0.0...5.0
    public static let defaultHoldSeconds = 0.5

    public var pid: Int32
    public var bundleID: String
    public var appPath: String
    public var from: DragEndpoint
    public var to: DragEndpoint
    public var modifiers: [Modifier]
    /// How long the pointer rests on the end point before it is released.
    public var holdSeconds: Double

    /// The decoder turns `bundle_id` into `bundleId`, so that is the key spelled here.
    private enum CodingKeys: String, CodingKey {
        case pid, appPath, from, to, modifiers, holdSeconds
        case bundleID = "bundleId"
    }

    public init(
        pid: Int32, bundleID: String, appPath: String, from: DragEndpoint, to: DragEndpoint,
        modifiers: [Modifier], holdSeconds: Double
    ) {
        self.pid = pid
        self.bundleID = bundleID
        self.appPath = appPath
        self.from = from
        self.to = to
        self.modifiers = modifiers
        self.holdSeconds = holdSeconds
    }
}

/// Written by `mac-run` to `<dir>/request.json` (`DriverWire.requestFileName`). The driver answers on `127.0.0.1:<port>`, sending `token` first.
public struct DriverRequest: Equatable, Codable, Sendable {
    public var id: String
    public var port: UInt16
    public var token: String
    public var command: DriverCommand

    public init(id: String, port: UInt16, token: String, command: DriverCommand) {
        self.id = id
        self.port = port
        self.token = token
        self.command = command
    }
}

/// The part of a request that is enough to answer it: what the driver needs when it cannot read the command.
public struct DriverRequestHeader: Equatable, Codable, Sendable {
    public var id: String
    public var port: UInt16
    public var token: String
}

/// One line to the harness in the hidden copy of a live session, which answers with one `DriverResponse` line.
/// `hello` is answered once the copy has a window.
public struct LiveRequest: Equatable, Codable, Sendable {
    public var id: String
    public var command: DriverCommand
    /// The text of `type`: the copy is sandboxed and cannot read the `--text-file` that its arguments name.
    public var text: String?

    public init(id: String, command: DriverCommand, text: String? = nil) {
        self.id = id
        self.command = command
        self.text = text
    }
}

/// What XCUITest tells about an element and `AccessibilityNode` does not hold.
public struct NodeFacts: Equatable, Codable, Sendable {
    public var selected: Bool
    public var focused: Bool
    public var title: String
    public var placeholder: String
    /// Whether a click at the element's centre would reach it; nil where that is not known.
    public var hittable: Bool?

    public init(selected: Bool, focused: Bool, title: String, placeholder: String, hittable: Bool? = nil) {
        self.selected = selected
        self.focused = focused
        self.title = title
        self.placeholder = placeholder
        self.hittable = hittable
    }
}

extension NodeFacts {
    /// `roots` with the element that has the keyboard focus marked. `facts` and `isInKeyWindow` have one entry for
    /// each of their nodes, flattened. An element of the key window is preferred; of a focused element and a focused
    /// container of it, the element is the one marked. A window or a sheet has the focus when nothing in it does, so
    /// it is never marked.
    public static func markFocus(
        in roots: [AccessibilityNode], facts: [NodeFacts], isInKeyWindow: [Bool]
    ) -> [AccessibilityNode] {
        let nodes = roots.flatMap { $0.flattened() }
        let focusedIndexes = facts.indices.filter {
            facts[$0].focused && nodes[$0].role != "AXWindow" && nodes[$0].role != "AXSheet"
        }
        guard let focusedIndex = focusedIndexes.last(where: { isInKeyWindow[$0] }) ?? focusedIndexes.last
        else { return roots }
        var index = 0
        func mark(_ node: AccessibilityNode) -> AccessibilityNode {
            var marked = node
            if index == focusedIndex { marked.focused = true }
            index += 1
            marked.children = node.children.map(mark)
            return marked
        }
        return roots.map(mark)
    }
}

/// macOS's "Keyboard navigation" (System Settings > Keyboard), which a live session can switch on for its copy alone.
public enum KeyboardNavigation {
    public static let environmentVariable = "HARNESS_KEYBOARD_NAVIGATION"

    /// Why a copy that was to have it on does not. The harness writes these to a log the app writes to as well, so
    /// `mac-run` takes only these words from it.
    public enum Problem: String, CaseIterable, Sendable {
        case offInAppKit = "AppKit does not report it as on"
        case noAppKitButton = "Tab did not reach an AppKit button"
        case noSwiftUIButton = "Tab did not reach a SwiftUI button"
    }
}

/// `exitCode` is the exit code `macui` would give: 0 on success, 64, 65, 77, or 70 for a failure of the driver itself.
public struct DriverResponse: Equatable, Codable, Sendable {
    public var id: String
    public var exitCode: Int32
    public var message: String?
    /// The capture area's frame in screen points.
    public var window: Frame?
    public var tree: [AccessibilityNode]?
    public var pngBase64: String?
    /// The shape of the cursor that `pngBase64` shows, by its `NSCursor` name, or "custom" or "hidden"; only a live
    /// session's copy sends it, and only once its pointer has moved.
    public var cursor: String?
    public var menu: [MenuEntry]?
    /// One for each node of `tree`, in flattened order; only a live session's copy sends them.
    public var facts: [NodeFacts]?
    /// What `audit` found; only a live session's copy sends it.
    public var findings: [AuditFinding]?
    /// What `audit` could not check, in words.
    public var skipped: [String]?
    /// The database files a live app's copy holds open, in its answer to `hello`.
    public var openDatabases: [String]?

    public init(
        id: String, exitCode: Int32 = 0, message: String? = nil, window: Frame? = nil,
        tree: [AccessibilityNode]? = nil, pngBase64: String? = nil, menu: [MenuEntry]? = nil
    ) {
        self.id = id
        self.exitCode = exitCode
        self.message = message
        self.window = window
        self.tree = tree
        self.pngBase64 = pngBase64
        self.menu = menu
    }

    /// The response for an error thrown while serving request `id`.
    public init(id: String, error: Error) {
        let macUIError = error as? MacUIError ?? .internalFailure("\(error)")
        self.init(id: id, exitCode: macUIError.exitCode, message: macUIError.description)
    }
}

/// JSON of the request and response: snake_case keys, sorted when encoding.
public enum DriverJSON {
    public static func encode(_ response: DriverResponse) throws -> Data {
        try UICoreJSON.encode(response)
    }

    public static func encode(_ request: DriverRequest) throws -> Data {
        try UICoreJSON.encode(request)
    }

    public static func decodeRequest(from data: Data) throws -> DriverRequest {
        try makeDecoder().decode(DriverRequest.self, from: data)
    }

    public static func decodeRequestHeader(from data: Data) throws -> DriverRequestHeader {
        try makeDecoder().decode(DriverRequestHeader.self, from: data)
    }

    public static func encode(_ request: LiveRequest) throws -> Data {
        try UICoreJSON.encode(request)
    }

    public static func decodeLiveRequest(from data: Data) throws -> LiveRequest {
        try makeDecoder().decode(LiveRequest.self, from: data)
    }

    public static func decodeResponse(from data: Data) throws -> DriverResponse {
        try makeDecoder().decode(DriverResponse.self, from: data)
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}
