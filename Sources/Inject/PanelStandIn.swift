import AppKit
import ObjectiveC
import Security
import XCDriverCore

/// Stands in for an open or save panel, which another process would draw: a hidden window of the app with the
/// panel's controls, under the identifiers that XCUITest gives the panel's. It is never shown. It is presented as the
/// app presents the panel: as a modal dialog, a sheet of a window, or a window of its own.
@MainActor
class PanelStandIn: NSObject, NSWindowDelegate {
    /// The folders that hold every file a stand-in can give the app: the copy's own container, and its bundle.
    static var reachableFolders: [URL] { [URL(filePath: NSHomeDirectory()), Bundle.main.bundleURL] }
    /// Where an open panel starts when the app names no folder: that of the file chosen last, as the real one does.
    static var lastFolder = FileManager.default.temporaryDirectory.appending(path: PanelFiles.savedFolderName)
    /// The key under which a panel keeps the URLs chosen for it.
    nonisolated(unsafe) static var chosenURLsKey: UInt8 = 0
    /// The key under which a panel keeps its accessory view while the stand-in shows it: a panel forgets the view
    /// that another view holds.
    nonisolated(unsafe) static var accessoryViewKey: UInt8 = 0
    /// The key under which a panel keeps the stand-in that shows it.
    nonisolated(unsafe) static var standInKey: UInt8 = 0

    let panel: NSSavePanel
    let window = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
    let confirmButton: NSButton
    private let cancelButton: NSButton
    private let rows = PanelStandInRows()
    /// Ends the presentation. Holds the stand-in until then, as nothing else does.
    private var end: ((NSApplication.ModalResponse) -> Void)?

    init(panel: NSSavePanel, title: String, identifier: String) {
        self.panel = panel
        // AppKit's own declarations promise a string, and SwiftUI's panels give none.
        let prompt = panel.value(forKey: "prompt") as? String ?? ""
        confirmButton = NSButton(title: prompt.isEmpty ? title : prompt, target: nil, action: nil)
        cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
        super.init()
        confirmButton.target = self
        confirmButton.action = #selector(confirm)
        confirmButton.keyEquivalent = "\r"
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        cancelButton.keyEquivalent = "\u{1b}"
        Self.name(confirmButton, "OKButton")
        Self.name(cancelButton, "CancelButton")
        window.title = title
        window.delegate = self
        rows.handleKey = { [weak self] in self?.handle(key: $0) == true }
        window.isReleasedWhenClosed = false
        // A copy is never the active app, so a panel that hides then would never show.
        window.hidesOnDeactivate = false
        window.setAccessibilityIdentifier(identifier)
    }

    /// The controls of the panel, top to bottom; the message, the accessory view and the buttons are added to them.
    var controls: [NSView] { [] }
    var firstResponder: NSView? { nil }

    /// Whether the panel takes `event` itself, ahead of its buttons.
    func handle(key event: NSEvent) -> Bool { false }

    /// The URLs that confirming the panel now chooses; nil when there is nothing to choose.
    func findChosenURLs() -> [URL]? { nil }

    /// A control's accessibility element is its cell, which does not take the identifier of the control.
    static func name(_ control: NSControl, _ identifier: String) {
        control.cell?.setAccessibilityIdentifier(identifier)
    }

    /// Whether the app could use such a panel on a desktop, which one of `entitlements` allows, and the copy has a
    /// container of its own: outside one, the temporary folder is the user's own.
    static func canStandIn(_ kind: String, entitledBy entitlements: [String]) -> Bool {
        guard entitlements.contains(where: hasEntitlement) else {
            say("no \(kind) panel: the app lacks \(entitlements[entitlements.count - 1])")
            return false
        }
        return NSHomeDirectory().contains("/Library/Containers/")
    }

    private static func hasEntitlement(_ name: String) -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, name as CFString, nil) as? Bool == true
    }

    func runModal() -> NSApplication.ModalResponse {
        window.setAccessibilitySubrole(.dialog)
        prepare { NSApp.stopModal(withCode: $0) }
        window.makeKeyAndOrderFront(nil)
        let response = NSApp.runModal(for: window)
        close()
        return response
    }

    /// A sheet is modal to its window only, and AppKit runs the handler as it does for any sheet.
    func beginSheet(for parent: NSWindow, done: @escaping (NSApplication.ModalResponse) -> Void) {
        prepare { [window] in parent.endSheet(window, returnCode: $0) }
        parent.beginSheet(window) { response in
            self.close()
            done(response)
        }
        window.makeKey()
    }

    func begin(done: @escaping (NSApplication.ModalResponse) -> Void) {
        window.setAccessibilitySubrole(.dialog)
        prepare { response in
            self.close()
            done(response)
        }
        window.makeKeyAndOrderFront(nil)
    }

    private func prepare(end: @escaping (NSApplication.ModalResponse) -> Void) {
        self.end = end
        objc_setAssociatedObject(panel, &Self.standInKey, self, .OBJC_ASSOCIATION_ASSIGN)
        let buttons = NSStackView(views: [cancelButton, confirmButton])
        let text = panel.value(forKey: "message") as? String ?? ""
        let message = text.isEmpty ? [] : [NSTextField(wrappingLabelWithString: text)]
        let accessory = panel.accessoryView.map { [$0] } ?? []
        objc_setAssociatedObject(panel, &Self.accessoryViewKey, accessory.first, .OBJC_ASSOCIATION_RETAIN)
        rows.setViews(message + controls + accessory + [buttons], in: .leading)
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        window.contentView = rows
        window.setContentSize(rows.fittingSize)
        window.center()
        if let firstResponder { window.makeFirstResponder(firstResponder) }
    }

    private func close() {
        window.orderOut(nil)
        objc_setAssociatedObject(panel, &Self.standInKey, nil, .OBJC_ASSOCIATION_ASSIGN)
        // The app keeps its accessory view, to read now and to show the next time.
        if let accessory = panel.accessoryView {
            accessory.removeFromSuperview()
            objc_setAssociatedObject(panel, &Self.accessoryViewKey, nil, .OBJC_ASSOCIATION_RETAIN)
            panel.accessoryView = accessory
        }
        end = nil
    }

    @objc func confirm() {
        guard confirmButton.isEnabled, let urls = findChosenURLs(), let first = urls.first else { return }
        for url in urls {
            if let error = findRefusal(of: url) {
                NSAlert(error: error).runModal()
                return
            }
        }
        Self.lastFolder = first.deletingLastPathComponent()
        objc_setAssociatedObject(panel, &Self.chosenURLsKey, urls, .OBJC_ASSOCIATION_RETAIN)
        end?(.OK)
    }

    /// The delegate's reason not to take `url`. It is asked by selector: Swift 6.4 crashes while it compiles a call of
    /// the optional, throwing `panel(_:validate:)`.
    private func findRefusal(of url: URL) -> NSError? {
        let selector = NSSelectorFromString("panel:validateURL:error:")
        guard let delegate = panel.delegate as? NSObject, delegate.responds(to: selector) else { return nil }
        typealias Validate = @convention(c) (AnyObject, Selector, AnyObject, NSURL, AutoreleasingUnsafeMutablePointer<NSError?>) -> ObjCBool
        let validate = unsafeBitCast(delegate.method(for: selector), to: Validate.self)
        var error: NSError?
        if validate(delegate, selector, panel, url as NSURL, &error).boolValue { return nil }
        return error ?? NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError)
    }

    @objc func cancel() {
        objc_setAssociatedObject(panel, &Self.chosenURLsKey, nil, .OBJC_ASSOCIATION_RETAIN)
        end?(.cancel)
    }
}

/// The panel's content, which sees each key equivalent before the controls in it do, as a panel's own shortcuts come
/// first on a desktop.
private final class PanelStandInRows: NSStackView {
    var handleKey: ((NSEvent) -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleKey?(event) == true || super.performKeyEquivalent(with: event)
    }
}

private func makeStandIn(for panel: NSSavePanel) -> PanelStandIn? {
    MainActor.assumeIsolated {
        if let openPanel = panel as? NSOpenPanel { return OpenPanelStandIn(openPanel: openPanel) }
        return SavePanelStandIn(savePanel: panel)
    }
}

@MainActor
private func findStandIn(of panel: NSSavePanel) -> PanelStandIn? {
    objc_getAssociatedObject(panel, &PanelStandIn.standInKey) as? PanelStandIn
}

/// Answers `runModal`, `beginSheetModal(for:)` and `begin` of open and save panels, which SwiftUI's `fileExporter`
/// and `fileImporter` use too. `block` is what reports a panel that cannot be stood in for.
@MainActor
func standInForPanels(otherwise block: @escaping @MainActor (String, AnyObject) -> Void) {
    typealias Done = @convention(block) (Int) -> Void
    for cls in [NSSavePanel.self, NSOpenPanel.self] as [AnyClass] {
        replace(cls, "runModal", { (panel: NSSavePanel) -> Int in
            MainActor.assumeIsolated {
                if let standIn = makeStandIn(for: panel) { return standIn.runModal().rawValue }
                block("runModal", panel)
                return NSApplication.ModalResponse.cancel.rawValue
            }
        } as @convention(block) (NSSavePanel) -> Int)
        replace(cls, "beginSheetModalForWindow:completionHandler:", { (panel: NSSavePanel, parent: NSWindow, done: Done?) in
            MainActor.assumeIsolated {
                guard let standIn = makeStandIn(for: panel) else { return block("panel sheet", panel) }
                standIn.beginSheet(for: parent) { done?($0.rawValue) }
            }
        } as @convention(block) (NSSavePanel, NSWindow, Done?) -> Void)
        replace(cls, "beginWithCompletionHandler:", { (panel: NSSavePanel, done: Done?) in
            MainActor.assumeIsolated {
                guard let standIn = makeStandIn(for: panel) else { return block("panel begin", panel) }
                standIn.begin { done?($0.rawValue) }
            }
        } as @convention(block) (NSSavePanel, Done?) -> Void)
        // The app's own way to close a panel; `NSOpenPanel` inherits or overrides these.
        replace(cls, "cancel:", { (panel: NSSavePanel, _: AnyObject?) in
            MainActor.assumeIsolated { findStandIn(of: panel)?.cancel() }
        } as @convention(block) (NSSavePanel, AnyObject?) -> Void)
        replace(cls, "ok:", { (panel: NSSavePanel, _: AnyObject?) in
            MainActor.assumeIsolated { findStandIn(of: panel)?.confirm() }
        } as @convention(block) (NSSavePanel, AnyObject?) -> Void)
    }
    standInForChosenURLs()
    standInForAccessoryViews()
}

/// SwiftUI reads the private security-scoped pair, the app the public one.
@MainActor
private func standInForChosenURLs() {
    func chosenURLs(_ panel: AnyObject) -> [URL] {
        objc_getAssociatedObject(panel, &PanelStandIn.chosenURLsKey) as? [URL] ?? []
    }
    let first: @convention(block) (AnyObject) -> NSURL? = { chosenURLs($0).first as NSURL? }
    let all: @convention(block) (AnyObject) -> NSArray = { chosenURLs($0) as NSArray }
    for name in ["URL", "_securityScopedURL"] { replace(NSSavePanel.self, name, first) }
    replace(NSSavePanel.self, "_securityScopedURLs", all)
    replace(NSOpenPanel.self, "URL", first)
    replace(NSOpenPanel.self, "URLs", all)
}

@MainActor
private func standInForAccessoryViews() {
    let selector = NSSelectorFromString("accessoryView")
    guard let method = class_getInstanceMethod(NSSavePanel.self, selector) else { return say("missing accessoryView") }
    typealias Fn = @convention(c) (AnyObject, Selector) -> NSView?
    let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
    let block: @convention(block) (AnyObject) -> NSView? = { panel in
        objc_getAssociatedObject(panel, &PanelStandIn.accessoryViewKey) as? NSView ?? original(panel, selector)
    }
    replace(NSSavePanel.self, "accessoryView", block)
}
