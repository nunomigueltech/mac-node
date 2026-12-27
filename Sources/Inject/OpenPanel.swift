import AppKit
import UICore
import UniformTypeIdentifiers
import XCDriverCore

/// Stands in for an open panel: the list of one folder, and the field that ⇧⌘G or a typed "/" opens for a path. It
/// hands the app only files of `reachableFolders`, symbolic links followed, and the app reads them itself. A file that
/// a test keeps outside them is given to the copy first (see `ProvidedFiles`).
@MainActor
final class OpenPanelStandIn: PanelStandIn, NSTableViewDataSource, NSTableViewDelegate {
    private struct Entry {
        let url: URL
        let isFolder: Bool
        let isChoosable: Bool
    }

    private let openPanel: NSOpenPanel
    private let table = NSTableView()
    private let pathField = NSTextField()
    private let folderLabel = NSTextField(labelWithString: "")
    private let refusal = NSTextField(labelWithString: "")
    private var folder: URL
    private var entries: [Entry] = []

    /// Nil where the app could not open a file on a desktop, or the copy has no container of its own.
    init?(openPanel: NSOpenPanel) {
        guard Self.canStandIn(
            "open", entitledBy: ["com.apple.security.files.user-selected.read-only", "com.apple.security.files.user-selected.read-write"])
        else { return nil }
        self.openPanel = openPanel
        let named = openPanel.directoryURL.flatMap { PanelFiles.isInside($0, folders: Self.reachableFolders) ? $0 : nil }
        folder = named ?? Self.lastFolder
        super.init(panel: openPanel, title: "Open", identifier: "open-panel")

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.width = 440
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 20
        table.allowsMultipleSelection = openPanel.allowsMultipleSelection
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClickedRow)
        table.setAccessibilityIdentifier("harnessOpenFiles")
        pathField.isHidden = true
        pathField.widthAnchor.constraint(equalToConstant: 440).isActive = true
        Self.name(pathField, "PathTextField")
        Self.name(folderLabel, "harnessOpenFolder")
        Self.name(refusal, "harnessOpenRefusal")
        folderLabel.lineBreakMode = .byTruncatingMiddle
        folderLabel.widthAnchor.constraint(equalToConstant: 440).isActive = true
        show(folder)
    }

    override var controls: [NSView] {
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.widthAnchor.constraint(equalToConstant: 460).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 240).isActive = true
        return [folderLabel, pathField, scroll, refusal]
    }

    override var firstResponder: NSView? { table }

    /// With nothing selected, a panel that chooses folders chooses the one it shows.
    override func findChosenURLs() -> [URL]? {
        // After a path that was refused, or with one typed and not gone to, the selection is not what was asked for.
        guard refusal.stringValue.isEmpty, pathField.isHidden else { return nil }
        let selected = table.selectedRowIndexes.map { entries[$0] }
        if selected.isEmpty, !openPanel.canChooseDirectories { return nil }
        let urls = selected.isEmpty ? [folder] : selected.map(\.url)
        let areReachable = urls.allSatisfy { PanelFiles.isInside($0, folders: Self.reachableFolders) }
        return selected.allSatisfy(\.isChoosable) && areReachable ? urls : nil
    }

    private func refuse(_ reason: String) {
        table.deselectAll(nil)
        refusal.stringValue = reason
        updateConfirmButton()
    }

    private func show(_ folder: URL) {
        self.folder = folder
        refusal.stringValue = ""
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .contentTypeKey]
        let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)) ?? []
        entries = found
            .filter { PanelFiles.isInside($0, folders: Self.reachableFolders) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map(makeEntry)
        folderLabel.stringValue = folder.path
        table.reloadData()
        table.deselectAll(nil)
        updateConfirmButton()
    }

    private func makeEntry(_ url: URL) -> Entry {
        let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .contentTypeKey])
        let isFolder = values?.isDirectory == true && values?.isPackage != true
        let isChoosable = PanelFiles.isChoosable(
            isFolder: isFolder, type: values?.contentType, allowedTypes: openPanel.allowedContentTypes,
            canChooseFiles: openPanel.canChooseFiles, canChooseFolders: openPanel.canChooseDirectories)
        let isEnabled = panel.delegate?.panel?(panel, shouldEnable: url) ?? true
        return Entry(url: url, isFolder: isFolder, isChoosable: isChoosable && isEnabled)
    }

    private func updateConfirmButton() {
        confirmButton.isEnabled = findChosenURLs() != nil
    }

    /// ⇧⌘G or "/" opens the path field. In it, Return goes to the path and Escape closes it, ahead of the buttons.
    override func handle(key event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let characters = event.charactersIgnoringModifiers ?? ""
        let held = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if held == [.command, .shift], characters.lowercased() == "g" {
            openPathField(with: "")
            return true
        }
        if pathField.isHidden {
            guard characters == "/", held.isDisjoint(with: [.command, .control]) else { return false }
            openPathField(with: "/")
            return true
        }
        switch characters {
        case "\r": goToTypedPath()
        case "\u{1b}": closePathField()
        default: return false
        }
        return true
    }

    private func openPathField(with text: String) {
        refusal.stringValue = ""
        pathField.stringValue = text
        pathField.isHidden = false
        updateConfirmButton()
        window.makeFirstResponder(pathField)
        pathField.currentEditor()?.selectedRange = NSRange(location: (text as NSString).length, length: 0)
    }

    private func closePathField() {
        pathField.isHidden = true
        updateConfirmButton()
        window.makeFirstResponder(table)
    }

    /// A folder is shown; a file is selected in its folder.
    private func goToTypedPath() {
        let typed = pathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        closePathField()
        guard let url = ProvidedFiles.findFile(namedBy: typed),
            PanelFiles.isInside(url, folders: Self.reachableFolders), FileManager.default.fileExists(atPath: url.path)
        else {
            return refuse("No file that this copy can open: \(typed)")
        }
        var isFolder: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
        if isFolder.boolValue, !NSWorkspace.shared.isFilePackage(atPath: url.path) { return show(url) }
        let parent = url.deletingLastPathComponent()
        // The app's bundle is itself reachable, the folder it lies in is not.
        guard PanelFiles.isInside(parent, folders: Self.reachableFolders) else {
            return refuse("This panel does not open \(url.lastPathComponent)")
        }
        show(parent)
        guard let row = entries.firstIndex(where: { $0.url.lastPathComponent == url.lastPathComponent }),
            entries[row].isChoosable
        else {
            return refuse("This panel does not open \(url.lastPathComponent)")
        }
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    @objc private func openClickedRow() {
        guard entries.indices.contains(table.clickedRow) else { return }
        let row = table.clickedRow
        if entries[row].isFolder { return show(entries[row].url) }
        // A double-click on a disabled file leaves an earlier selection, which is not what was double-clicked.
        if entries[row].isChoosable, table.selectedRowIndexes.contains(row) { confirm() }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = entries[row]
        let name = NSTextField(labelWithString: entry.url.lastPathComponent)
        name.textColor = entry.isChoosable || entry.isFolder ? .labelColor : .disabledControlTextColor
        return name
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        entries[row].isChoosable || entries[row].isFolder
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !table.selectedRowIndexes.isEmpty { refusal.stringValue = "" }
        updateConfirmButton()
    }
}

/// The files that a test keeps outside the copy's reach and names by path. Whoever drives the copy sends their bytes,
/// and each lies in the copy's container under its whole path, so that the typed path finds it.
@MainActor
enum ProvidedFiles {
    private static var folder = makeFolderName()

    private static func makeFolderName() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "\(PanelFiles.providedFolderName)/\(UUID().uuidString)")
    }

    /// Nil `bytes` make a folder. A path that is here already is being given again, with all that it holds now: it
    /// goes to a new folder, so that what was deleted since is not listed.
    static func add(_ bytes: Data?, at path: String) throws {
        guard NSHomeDirectory().contains("/Library/Containers/"),
            var location = PanelFiles.mirroredLocation(of: path, under: folder)
        else { throw MacUIError.invalidInput("Cannot give the copy a file at \(path.debugDescription)") }
        if FileManager.default.fileExists(atPath: location.path) {
            folder = makeFolderName()
            location = PanelFiles.mirroredLocation(of: path, under: folder)!
        }
        guard let bytes else {
            return try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: location)
    }

    /// The copy of the file given under this path, or else the file at the path itself.
    static func findFile(namedBy path: String) -> URL? {
        guard path.hasPrefix("/") || path.hasPrefix("~") else { return nil }
        let expanded = (path as NSString).expandingTildeInPath
        if let copy = PanelFiles.mirroredLocation(of: expanded, under: folder), FileManager.default.fileExists(atPath: copy.path) {
            return copy
        }
        return URL(filePath: expanded)
    }
}
