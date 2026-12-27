import AppKit
import UniformTypeIdentifiers
import XCDriverCore

/// Stands in for a save panel, with a name field. The URL it hands the app lies in a new folder in the temporary
/// folder of the copy's own container, and the app writes the file itself. The harness deletes none of these files.
@MainActor
final class SavePanelStandIn: PanelStandIn, NSTextFieldDelegate {
    /// Without it, the file that a save panel chooses cannot be written.
    private static let writeEntitlement = "com.apple.security.files.user-selected.read-write"

    private let nameField: NSTextField
    private let folder: URL
    private let allowedExtensions: [String]

    /// Nil where the app could not save on a desktop, or no file could stay in the copy's container.
    init?(savePanel: NSSavePanel) {
        guard Self.hasEntitlement(Self.writeEntitlement) else {
            say("no save panel: the app lacks \(Self.writeEntitlement)")
            return nil
        }
        // Outside a container the temporary folder is the user's own.
        guard NSHomeDirectory().contains("/Library/Containers/") else { return nil }
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("harness-saved/\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            say("cannot create the folder for a saved file: \(error)")
            return nil
        }
        allowedExtensions = savePanel.allowedContentTypes.compactMap(\.preferredFilenameExtension)
        nameField = NSTextField(string: savePanel.value(forKey: "nameFieldStringValue") as? String ?? "")
        super.init(panel: savePanel, title: "Save", identifier: "save-panel")
        nameField.delegate = self
        nameField.widthAnchor.constraint(equalToConstant: 440).isActive = true
        Self.name(nameField, "saveAsNameTextField")
    }

    override var controls: [NSView] {
        let types = NSTextField(labelWithString: panel.allowedContentTypes.map(\.identifier).joined(separator: " "))
        Self.name(types, "harnessSaveAllowedTypes")
        let folderPath = NSTextField(labelWithString: folder.path)
        Self.name(folderPath, "harnessSaveFolder")
        folderPath.lineBreakMode = .byTruncatingMiddle
        folderPath.widthAnchor.constraint(equalToConstant: 440).isActive = true
        return [nameField, types, folderPath]
    }

    override var firstResponder: NSView? { nameField }

    override func findChosenURLs() -> [URL]? {
        guard var name = SavedFileName.resolve(nameField.stringValue, allowedExtensions: allowedExtensions) else { return nil }
        if let delegate = panel.delegate, delegate.responds(to: #selector(NSOpenSavePanelDelegate.panel(_:userEnteredFilename:confirmed:))) {
            guard let entered = delegate.panel?(panel, userEnteredFilename: name, confirmed: true) else { return nil }
            name = entered
        }
        return [folder.appendingPathComponent(name)]
    }

    /// Escape in the name field cancels the panel; the field would else offer completions.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard command == #selector(NSResponder.cancelOperation(_:)) else { return false }
        cancel()
        return true
    }
}
