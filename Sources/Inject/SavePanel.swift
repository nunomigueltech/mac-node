import AppKit
import ObjectiveC
import Security
import UniformTypeIdentifiers
import XCDriverCore

/// Stands in for a save panel, which another process would draw: a hidden window of the app with a name field and
/// two buttons, under the identifiers that XCUITest gives the panel's, run as a modal session like the panel. The panel
/// is never shown. The URL it hands the app lies in a new folder in the temporary folder of the copy's own container,
/// and the app writes the file itself. The harness deletes none of these files.
@MainActor
final class SavePanelStandIn: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    static let identifier = "save-panel"
    /// The key under which a panel keeps the URL chosen for it.
    nonisolated(unsafe) static var chosenURLKey: UInt8 = 0
    /// Without it, the file that a save panel chooses cannot be written.
    private static let writeEntitlement = "com.apple.security.files.user-selected.read-write"

    private let window: NSPanel
    private let nameField: NSTextField
    private let folder: URL
    private let allowedExtensions: [String]
    private var chosenURL: URL?

    /// Waits for the test's answer. Nil where the app could not save on a desktop, or no file could stay in the copy's
    /// container.
    static func run(_ panel: NSSavePanel) -> NSApplication.ModalResponse? {
        guard hasEntitlement(writeEntitlement) else {
            say("no save panel: the app lacks \(writeEntitlement)")
            return nil
        }
        // Outside a container the temporary folder is the user's own.
        guard NSHomeDirectory().contains("/Library/Containers/") else { return nil }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("harness-saved/\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            say("cannot create the folder for a saved file: \(error)")
            return nil
        }
        let standIn = SavePanelStandIn(panel: panel, folder: folder)
        defer { standIn.window.orderOut(nil) }
        standIn.window.makeKeyAndOrderFront(nil)
        standIn.window.makeFirstResponder(standIn.nameField)
        let response = NSApp.runModal(for: standIn.window)
        objc_setAssociatedObject(panel, &chosenURLKey, standIn.chosenURL, .OBJC_ASSOCIATION_RETAIN)
        return response
    }

    private static func hasEntitlement(_ name: String) -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, name as CFString, nil) as? Bool == true
    }

    private init(panel: NSSavePanel, folder: URL) {
        self.folder = folder
        allowedExtensions = panel.allowedContentTypes.compactMap(\.preferredFilenameExtension)
        nameField = NSTextField(string: panel.nameFieldStringValue)
        window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 160), styleMask: [.titled], backing: .buffered,
            defer: false)
        super.init()
        window.delegate = self
        nameField.delegate = self
        window.title = "Save"
        window.isReleasedWhenClosed = false
        window.setAccessibilityIdentifier(Self.identifier)
        window.setAccessibilitySubrole(.dialog)
        Self.name(nameField, "saveAsNameTextField")
        let types = NSTextField(labelWithString: panel.allowedContentTypes.map(\.identifier).joined(separator: " "))
        Self.name(types, "harnessSaveAllowedTypes")
        let folderPath = NSTextField(labelWithString: folder.path)
        Self.name(folderPath, "harnessSaveFolder")
        folderPath.lineBreakMode = .byTruncatingMiddle
        let save = NSButton(title: panel.prompt.isEmpty ? "Save" : panel.prompt, target: self, action: #selector(save))
        Self.name(save, "OKButton")
        save.keyEquivalent = "\r"
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        Self.name(cancel, "CancelButton")
        cancel.keyEquivalent = "\u{1b}"
        let rows: [NSView] = [nameField, types, folderPath, cancel, save]
        for (index, view) in rows.enumerated() {
            view.frame = NSRect(x: 20, y: 130 - index * 28, width: 440, height: 22)
            window.contentView?.addSubview(view)
        }
        window.center()
    }

    /// A control's accessibility element is its cell, which does not take the identifier of the control.
    private static func name(_ control: NSControl, _ identifier: String) {
        control.cell?.setAccessibilityIdentifier(identifier)
    }

    @objc private func save() {
        guard let name = SavedFileName.resolve(nameField.stringValue, allowedExtensions: allowedExtensions) else { return }
        chosenURL = folder.appendingPathComponent(name)
        NSApp.stopModal(withCode: .OK)
    }

    /// Escape in the name field cancels the panel; the field would else offer completions.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard command == #selector(NSResponder.cancelOperation(_:)) else { return false }
        cancel()
        return true
    }

    @objc private func cancel() { NSApp.stopModal(withCode: .cancel) }
}

/// Only a save panel run with `runModal` is answered; an open panel and the other ways to show a save panel stay
/// blocked. `block` is what reports a panel that cannot be stood in for.
@MainActor
func standInForSavePanels(otherwise block: @escaping @MainActor (AnyObject) -> Void) {
    replace(NSSavePanel.self, "runModal", { (panel: NSSavePanel) -> Int in
        MainActor.assumeIsolated {
            if let response = SavePanelStandIn.run(panel) { return response.rawValue }
            block(panel)
            return NSApplication.ModalResponse.cancel.rawValue
        }
    } as @convention(block) (NSSavePanel) -> Int)
    replace(NSSavePanel.self, "URL", { (panel: AnyObject) -> NSURL? in
        objc_getAssociatedObject(panel, &SavePanelStandIn.chosenURLKey) as? NSURL
    } as @convention(block) (AnyObject) -> NSURL?)
}
