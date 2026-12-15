import AppKit
import CoreGraphics
import Foundation

/// A running app as the desktop shows it. `bundleID` is nil for a process without a bundle.
struct DesktopApp: Equatable, Sendable {
    let name: String
    let pid: Int32
    let bundleID: String?
    let isRegular: Bool
    let isHidden: Bool
}

/// A window of the system's permission and notification dialogs, which no app of ours owns.
struct SystemDialog: Equatable, Sendable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
}

/// Clears builder's desktop for a macOS UI run: the other regular apps are hidden, never quit, and the app
/// under test is brought to the front. The readings and actions are injected so that tests never touch a
/// desktop; `live` is the only one that does.
struct DesktopPreparation: Sendable {
    static let hideSettleSeconds: TimeInterval = 1
    static let finderBundleID = "com.apple.finder"
    static let systemDialogOwnerName = "UserNotificationCenter"

    var readApps: @Sendable () -> [DesktopApp]
    var readSystemDialogs: @Sendable () -> [SystemDialog]
    var hideApp: @Sendable (Int32) -> Void
    /// Asks the app itself, not the list from `readApps`. An app that has exited counts as hidden.
    var isAppHidden: @Sendable (Int32) -> Bool
    var activateApp: @Sendable (Int32) -> Void
    var pause: @Sendable (TimeInterval) -> Void

    /// Hides every visible regular app except the one with `bundleID`, then reports what stayed visible and
    /// whether a system dialog is on screen. Never fails: a line to `log` says what did not work.
    func hideOtherApps(except bundleID: String?, log: (String) -> Void) {
        let toHide = Self.chooseAppsToHide(from: readApps(), keeping: bundleID)
        if !toHide.isEmpty {
            toHide.forEach { hideApp($0.pid) }
            pause(Self.hideSettleSeconds)
            let hidden = toHide.filter { isAppHidden($0.pid) }
            let notHidden = toHide.filter { !isAppHidden($0.pid) }
            if !hidden.isEmpty { log(Self.describeHidden(hidden)) }
            notHidden.forEach { log("Could not hide \(Self.describe($0))") }
        }
        readSystemDialogs().forEach { log(Self.describeUnanswerableDialog($0)) }
    }

    func bringToFront(pid: Int32) {
        activateApp(pid)
    }

    // MARK: Pure parts

    /// The regular apps that are not hidden yet, leaving out the app under test. Finder is one of them:
    /// hiding it only takes its windows off the screen.
    static func chooseAppsToHide(from apps: [DesktopApp], keeping bundleID: String?) -> [DesktopApp] {
        apps.filter { $0.isRegular && !$0.isHidden && ($0.bundleID == nil || $0.bundleID != bundleID) }
    }

    static func describeHidden(_ apps: [DesktopApp]) -> String {
        "Hid " + apps.map(describe).joined(separator: ", ")
    }

    static func describeUnanswerableDialog(_ dialog: SystemDialog) -> String {
        "A system dialog (\(systemDialogOwnerName)) is on builder's desktop at \(dialog.x),\(dialog.y) "
            + "\(dialog.width)x\(dialog.height); mac-node cannot dismiss it, and clicks under it do not reach the app"
    }

    private static func describe(_ app: DesktopApp) -> String {
        "\(app.name) (pid \(app.pid))"
    }
}

// MARK: - The real desktop

extension DesktopPreparation {
    static let live = DesktopPreparation(
        readApps: readRunningApps, readSystemDialogs: readOnScreenSystemDialogs,
        // hide() returns false even when it worked, so `hideOtherApps` reads isHidden again instead.
        hideApp: { _ = NSRunningApplication(processIdentifier: $0)?.hide() },
        // NSWorkspace's app list is refreshed through the main run loop, which this process never runs, so it
        // stays stale after hide(); a fresh NSRunningApplication reports the current state.
        isAppHidden: { NSRunningApplication(processIdentifier: $0)?.isHidden ?? true },
        activateApp: { _ = NSRunningApplication(processIdentifier: $0)?.activate() },
        pause: { Thread.sleep(forTimeInterval: $0) })

    private static func readRunningApps() -> [DesktopApp] {
        NSWorkspace.shared.runningApplications.map {
            DesktopApp(
                name: $0.localizedName ?? $0.bundleIdentifier ?? "pid \($0.processIdentifier)",
                pid: $0.processIdentifier, bundleID: $0.bundleIdentifier,
                isRegular: $0.activationPolicy == .regular, isHidden: $0.isHidden)
        }
    }

    private static func readOnScreenSystemDialogs() -> [SystemDialog] {
        let windows =
            CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.compactMap { window in
            guard window[kCGWindowOwnerName as String] as? String == systemDialogOwnerName,
                let boundsEntry = window[kCGWindowBounds as String] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: boundsEntry as CFDictionary)
            else { return nil }
            return SystemDialog(
                x: Int(bounds.minX), y: Int(bounds.minY), width: Int(bounds.width), height: Int(bounds.height))
        }
    }
}
