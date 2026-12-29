import AppKit
import CoreGraphics
import Foundation
import UICore

/// A running app as the desktop shows it. `bundleID` is nil for a process without a bundle.
struct DesktopApp: Equatable, Sendable {
    let name: String
    let pid: Int32
    let bundleID: String?
    let isRegular: Bool
    let isHidden: Bool
    /// Whether the app owns a normal window that is on screen now; an app without one, such as a Finder with
    /// no windows, has nothing to hide.
    let hasOnScreenWindow: Bool
}

/// A process as the system lists it, read fresh each time. `executablePath` has its symlinks resolved.
struct RunningProcess: Hashable, Sendable {
    let name: String
    let pid: Int32
    let executablePath: String
    /// Microseconds since 1970, which with `pid` tells a process from a later one that got its id.
    var startedAt: UInt64 = 0
}

/// A window on the desktop that only a person may answer or close.
struct SystemDialog: Equatable, Sendable {
    let ownerName: String
    let frame: Frame
}

/// Clears builder's desktop for a macOS UI run: the other regular apps are hidden, never quit, and the app
/// under test is brought to the front. The readings and actions are injected so that tests never touch a
/// desktop; `live` is the only one that does.
struct DesktopPreparation: Sendable {
    static let hideSettleSeconds: TimeInterval = 1
    static let finderBundleID = "com.apple.finder"
    static let privacyDialogOwnerName = "UserNotificationCenter"
    /// loginwindow draws the out-of-memory window "Force Quit Applications". Its size is the one thing known of it
    /// while it is open, and tells it from loginwindow's restart, log out and lock windows.
    static let outOfMemoryDialogOwnerName = "loginwindow"
    static let outOfMemoryDialogSize = CGSize(width: 392, height: 458)
    static let outOfMemoryDialogSizeTolerance: CGFloat = 4
    static let quitGraceSeconds: TimeInterval = 5
    static let quitPollSeconds: TimeInterval = 0.1
    static let forceStopSeconds: TimeInterval = 5
    static let minimumWindowSide: CGFloat = 100

    var readApps: @Sendable () -> [DesktopApp]
    var readSystemDialogs: @Sendable () -> [SystemDialog]
    /// Whether the process owns a normal window that is on screen now, read from the window list, which needs
    /// no permission.
    var hasOnScreenWindow: @Sendable (Int32) -> Bool
    /// How many windows each app owns, hidden apps' windows included; see `readWindowCountsByOwner`.
    var readWindowCounts: @Sendable () -> [String: Int]
    var hideApp: @Sendable (Int32) -> Void
    /// Asks the app itself, not the list from `readApps`. An app that has exited counts as hidden.
    var isAppHidden: @Sendable (Int32) -> Bool
    var activateApp: @Sendable (Int32) -> Void
    var pause: @Sendable (TimeInterval) -> Void
    /// Not `readApps`: that list is a snapshot this process never refreshes, so it misses apps launched later.
    var readProcesses: @Sendable () -> [RunningProcess]
    /// The arguments the process was started with, its own name first; empty when they cannot be read.
    var readLaunchArguments: @Sendable (Int32) -> [String]
    var requestQuit: @Sendable (Int32) -> Void
    var forceQuit: @Sendable (Int32) -> Void
    /// Asks the system, because `NSRunningApplication.isTerminated` only updates through the main run loop.
    var isProcessRunning: @Sendable (Int32) -> Bool
    /// The physical memory the process holds, compressed memory included; nil when it cannot be read.
    var readFootprintBytes: @Sendable (Int32) -> UInt64?
    /// nil when the process is gone.
    var readParentPID: @Sendable (Int32) -> Int32?
    /// The session of the process, which it keeps when its parent ends; nil when the process is gone.
    var readSessionID: @Sendable (Int32) -> Int32?
    var readBootTime: @Sendable () -> Date

    /// Fails when a system dialog or the out-of-memory window is on screen: it swallows clicks meant for the
    /// app, and mac-node must not answer it. Never clicks or dismisses anything.
    func requireNoSystemDialog() throws {
        guard let dialog = readSystemDialogs().first else { return }
        let requiredStep = dialog.ownerName == Self.outOfMemoryDialogOwnerName
            ? "the owner must close it at the Mac"
            : "someone at the Mac must answer it (for macui's screen-capture alert: Allow)"
        throw CommandLineError.internalFailure("\(Self.describeSystemDialog(dialog)); \(requiredStep). Nothing was clicked.")
    }

    /// Hides every visible regular app except the one with `bundleID`, and says what stayed visible.
    /// Never fails: a line to `log` says what did not work.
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
    }

    /// Stops what is still running from the stage. With mac-desktop held, nothing in the stage is legitimately
    /// running, and a leftover copy of the app under test would sit in front of the new one and take its clicks
    /// or be found instead of it.
    /// `liveSessionDirectories` are the folders of live sessions whose keeper is alive: their hidden copies run
    /// from the stage without the desktop.
    func stopLeftoversInStage(root: URL, keeping liveSessionDirectories: [URL], log: (String) -> Void) {
        stopProcesses(inside: root, keeping: liveSessionDirectories, log: log)
    }

    /// Stops every process whose executable is inside `directory`: the app a macOS UI test or a session
    /// left running, which LaunchServices started and neither xcodebuild's exit nor a stale pid ends. Asks each to quit, waits up to
    /// `quitGraceSeconds`, then forces the rest. Never fails.
    func stopProcesses(inside directory: URL, keeping keptDirectories: [URL] = [], log: (String) -> Void) {
        let resolved = { (url: URL) in url.resolvingSymlinksInPath().path(percentEncoded: false) }
        quitThenForce(origin: "still running from \(directory.lastPathComponent)", log: log) {
            let kept = keptDirectories.flatMap { Self.chooseProcessesToStop(from: readProcesses(), insideDirectory: resolved($0)) }
            return Self.chooseProcessesToStop(from: readProcesses(), insideDirectory: resolved(directory))
                .filter { process in !kept.contains { $0.pid == process.pid } }
        }
    }

    /// Stops every process with a path inside `directory` in its launch arguments, such as a test process that
    /// runs from Xcode and loads a bundle there. Signals those processes only, not their children. Never fails.
    func stopProcesses(launchedWith directory: URL, log: (String) -> Void) {
        let directoryPrefix = Self.directoryPrefix(directory)
        quitThenForce(origin: "still running from \(directory.lastPathComponent)", log: log) {
            readProcesses().filter { process in
                readLaunchArguments(process.pid).contains { $0.contains(directoryPrefix) }
            }
        }
    }

    /// Asks each process `findProcesses` returns to quit, waits up to `quitGraceSeconds`, then kills those it
    /// still returns, so that a process that has since taken the id of one of them is left alone.
    func quitThenForce(origin: String, log: (String) -> Void, findProcesses: () -> [RunningProcess]) {
        let leftRunning = findProcesses()
        guard !leftRunning.isEmpty else { return }
        leftRunning.forEach { requestQuit($0.pid) }
        waitWhile(Self.quitGraceSeconds) { leftRunning.contains { isProcessRunning($0.pid) } }
        let survivors = Set(forceStop(leftRunning, findProcesses: findProcesses))
        for process in leftRunning {
            log("\(Self.describeStop(of: process, survivors: survivors)), \(origin)")
        }
    }

    /// `Stopped <name> (pid <n>)`, or `Could not stop ...` for one of the `survivors`.
    static func describeStop(of process: RunningProcess, survivors: Set<RunningProcess>) -> String {
        "\(survivors.contains(process) ? "Could not stop" : "Stopped") \(process.name) (pid \(process.pid))"
    }

    /// Those of `processes` that `ancestorPID` started, directly or through others.
    func findDescendants(of ancestorPID: Int32, among processes: [RunningProcess]) -> [RunningProcess] {
        findDescendants(ofAny: [ancestorPID], among: processes)
    }

    func findDescendants(ofAny ancestorPIDs: Set<Int32>, among processes: [RunningProcess]) -> [RunningProcess] {
        processes.filter { process in
            var visitedPIDs: Set<Int32> = []
            var parentPID = readParentPID(process.pid)
            while let pid = parentPID, pid > 1, visitedPIDs.insert(pid).inserted {
                if ancestorPIDs.contains(pid) { return true }
                parentPID = readParentPID(pid)
            }
            return false
        }
    }

    /// Kills with SIGKILL, which no process can refuse, those of `processes` that `findProcesses` still returns,
    /// and waits up to `forceStopSeconds` for them to go. Returns the ones still running.
    func forceStop(_ processes: [RunningProcess], findProcesses: () -> [RunningProcess]) -> [RunningProcess] {
        func findSurvivors() -> [RunningProcess] {
            let found = Set(findProcesses())
            return processes.filter { found.contains($0) && isProcessRunning($0.pid) }
        }
        var survivors = findSurvivors()
        survivors.forEach { forceQuit($0.pid) }
        waitWhile(Self.forceStopSeconds) {
            survivors = findSurvivors()
            return !survivors.isEmpty
        }
        return survivors
    }

    private func waitWhile(_ limitSeconds: TimeInterval, _ isStillWaiting: () -> Bool) {
        var waitedSeconds: TimeInterval = 0
        while waitedSeconds < limitSeconds && isStillWaiting() {
            pause(Self.quitPollSeconds)
            waitedSeconds += Self.quitPollSeconds
        }
    }

    /// The processes whose executable is inside one of `directories` or whose launch arguments name a path there.
    func findProcesses(runningFrom directories: [URL]) -> [RunningProcess] {
        let executablePrefixes = directories.map { Self.directoryPrefix($0.resolvingSymlinksInPath()) }
        let argumentPrefixes = directories.map(Self.directoryPrefix)
        return readProcesses().filter { process in
            executablePrefixes.contains { process.executablePath.hasPrefix($0) }
                || readLaunchArguments(process.pid).contains { argument in argumentPrefixes.contains { argument.contains($0) } }
        }
    }

    private static func directoryPrefix(_ directory: URL) -> String {
        let path = directory.path(percentEncoded: false)
        return path.hasSuffix("/") ? path : path + "/"
    }

    /// The windows each app owns now that it did not own in `before`, one entry per app, as
    /// `Windows left open by the tests: Finder +2`; nil when no app has more windows. Names the app, not its
    /// windows: titles need Screen Recording.
    func describeWindowsLeftOpen(since before: [String: Int]) -> String? {
        Self.describeWindowsLeftOpen(before: before, after: readWindowCounts())
    }

    // MARK: Pure parts

    static func describeWindowsLeftOpen(before: [String: Int], after: [String: Int]) -> String? {
        let added = after.compactMap { owner, count -> String? in
            let addedCount = count - before[owner, default: 0]
            return addedCount > 0 ? "\(owner) +\(addedCount)" : nil
        }
        return added.isEmpty ? nil : "Windows left open by the tests: " + added.sorted().joined(separator: ", ")
    }

    static func chooseProcessesToStop(from processes: [RunningProcess], insideDirectory directory: String) -> [RunningProcess] {
        let directoryPrefix = directory.hasSuffix("/") ? directory : directory + "/"
        return processes.filter { $0.executablePath.hasPrefix(directoryPrefix) }
    }

    /// The executable path in a `KERN_PROCARGS2` buffer: a 4-byte argument count, then the path, then a NUL.
    static func launchPath(fromProcessArguments arguments: some Collection<UInt8>) -> String? {
        let pathBytes = arguments.dropFirst(MemoryLayout<Int32>.size).prefix { $0 != 0 }
        return pathBytes.isEmpty ? nil : String(decoding: pathBytes, as: UTF8.self)
    }

    /// The arguments in a `KERN_PROCARGS2` buffer: they follow the path and its NUL padding, each ending in a
    /// NUL, and the environment comes after them.
    static func launchArguments(fromProcessArguments arguments: some Collection<UInt8>) -> [String] {
        let argumentCount = arguments.prefix(MemoryLayout<Int32>.size).reversed().reduce(0) { $0 << 8 | Int($1) }
        return arguments.dropFirst(MemoryLayout<Int32>.size)
            .drop { $0 != 0 }.drop { $0 == 0 }
            .split(separator: 0, omittingEmptySubsequences: false)
            .prefix(argumentCount)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    /// The regular apps that are not hidden yet and show a window, leaving out the app under test. Finder is one
    /// of them: hiding it only takes its windows off the screen.
    static func chooseAppsToHide(from apps: [DesktopApp], keeping bundleID: String?) -> [DesktopApp] {
        apps.filter { $0.isRegular && !$0.isHidden && $0.hasOnScreenWindow && ($0.bundleID == nil || $0.bundleID != bundleID) }
    }

    static func describeHidden(_ apps: [DesktopApp]) -> String {
        "Hid " + apps.map(describe).joined(separator: ", ")
    }

    static func describeUnanswerableDialog(_ dialog: SystemDialog) -> String {
        describeSystemDialog(dialog) + "; mac-node cannot dismiss it, and clicks under it do not reach the app"
    }

    private static func describeSystemDialog(_ dialog: SystemDialog) -> String {
        let name = dialog.ownerName == outOfMemoryDialogOwnerName
            ? "A loginwindow dialog, normally the out-of-memory window \"Force Quit Applications\","
            : "A system dialog (\(dialog.ownerName))"
        let frame = dialog.frame
        return "\(name) is on builder's desktop at \(Int(frame.x)),\(Int(frame.y)) \(Int(frame.width))x\(Int(frame.height))"
    }

    /// The dialogs among the on-screen `windows`, as `CGWindowListCopyWindowInfo` lists them. loginwindow owns
    /// other windows too, so only one of the out-of-memory window's size counts, on any level.
    static func chooseSystemDialogs(from windows: [[String: Any]]) -> [SystemDialog] {
        windows.compactMap { window in
            guard let owner = window[kCGWindowOwnerName as String] as? String,
                let boundsEntry = window[kCGWindowBounds as String] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: boundsEntry as CFDictionary)
            else { return nil }
            let isOutOfMemoryDialog = owner == outOfMemoryDialogOwnerName
                && abs(bounds.width - outOfMemoryDialogSize.width) <= outOfMemoryDialogSizeTolerance
                && abs(bounds.height - outOfMemoryDialogSize.height) <= outOfMemoryDialogSizeTolerance
            guard owner == privacyDialogOwnerName || isOutOfMemoryDialog else { return nil }
            return SystemDialog(
                ownerName: owner,
                frame: Frame(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height))
        }
    }

    private static func describe(_ app: DesktopApp) -> String {
        "\(app.name) (pid \(app.pid))"
    }
}

// MARK: - The real desktop

extension DesktopPreparation {
    static let live = DesktopPreparation(
        readApps: readRunningApps, readSystemDialogs: readOnScreenSystemDialogs,
        hasOnScreenWindow: { readOwnerPIDsOfNormalWindows(options: .optionOnScreenOnly).contains($0) },
        readWindowCounts: readWindowCountsByOwner,
        // hide() returns false even when it worked, so `hideOtherApps` reads isHidden again instead.
        hideApp: { _ = NSRunningApplication(processIdentifier: $0)?.hide() },
        // NSWorkspace's app list is refreshed through the main run loop, which this process never runs, so it
        // stays stale after hide(); a fresh NSRunningApplication reports the current state.
        isAppHidden: { NSRunningApplication(processIdentifier: $0)?.isHidden ?? true },
        activateApp: { _ = NSRunningApplication(processIdentifier: $0)?.activate() },
        pause: { Thread.sleep(forTimeInterval: $0) },
        readProcesses: readAllProcesses,
        readLaunchArguments: { readProcessArgumentsBuffer(of: $0).map { launchArguments(fromProcessArguments: $0) } ?? [] },
        requestQuit: { pid in
            if let app = NSRunningApplication(processIdentifier: pid) { _ = app.terminate() } else { kill(pid, SIGTERM) }
        },
        // Not NSRunningApplication.forceTerminate(), which returns true and leaves a hung test process alive.
        forceQuit: { kill($0, SIGKILL) },
        isProcessRunning: { kill($0, 0) == 0 || errno != ESRCH },
        readFootprintBytes: readPhysicalFootprint,
        readParentPID: { readBSDInfo(of: $0).map { Int32(bitPattern: $0.pbi_ppid) } },
        readSessionID: { pid in
            let sessionID = getsid(pid)
            return sessionID > 0 ? sessionID : nil
        },
        readBootTime: readBootTime)

    /// The distant future when it cannot be read, so that no id recorded earlier is trusted.
    private static func readBootTime() -> Date {
        var bootTime = timeval()
        var size = MemoryLayout<timeval>.size
        var mib = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, UInt32(mib.count), &bootTime, &size, nil, 0) == 0 else { return .distantFuture }
        return Date(timeIntervalSince1970: TimeInterval(bootTime.tv_sec))
    }

    private static func readPhysicalFootprint(of pid: Int32) -> UInt64? {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return status == 0 ? usage.ri_phys_footprint : nil
    }

    private static func readStartTime(of pid: Int32) -> UInt64 {
        readBSDInfo(of: pid).map { $0.pbi_start_tvsec * 1_000_000 + $0.pbi_start_tvusec } ?? 0
    }

    private static func readBSDInfo(of pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return nil }
        return info
    }

    private static func readAllProcesses() -> [RunningProcess] {
        var pids = [Int32](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let pidCount = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size)))
        return pids.prefix(max(pidCount, 0)).compactMap { pid in
            guard pid > 0, let path = readExecutablePath(of: pid) else { return nil }
            let executable = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            return RunningProcess(
                name: executable.lastPathComponent, pid: pid, executablePath: executable.path(percentEncoded: false),
                startedAt: readStartTime(of: pid))
        }
    }

    /// `proc_pidpath` fails with ENOENT once the executable's folder has been moved (the confined delete moves a
    /// session into the stage's `.trash` while its app still runs), so the path the process was started with,
    /// which `ps` shows too, is the fallback.
    private static func readExecutablePath(of pid: Int32) -> String? {
        var pathBuffer = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count)) > 0 { return String(cString: pathBuffer) }
        return readProcessArgumentsBuffer(of: pid).flatMap { launchPath(fromProcessArguments: $0) }
    }

    private static func readProcessArgumentsBuffer(of pid: Int32) -> ArraySlice<UInt8>? {
        var argumentsSize = 0
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&mib, UInt32(mib.count), nil, &argumentsSize, nil, 0) == 0, argumentsSize > 0 else { return nil }
        var arguments = [UInt8](repeating: 0, count: argumentsSize)
        guard sysctl(&mib, UInt32(mib.count), &arguments, &argumentsSize, nil, 0) == 0 else { return nil }
        return arguments.prefix(argumentsSize)
    }

    private static func readRunningApps() -> [DesktopApp] {
        let pidsWithOnScreenWindow = readOwnerPIDsOfNormalWindows(options: .optionOnScreenOnly)
        return NSWorkspace.shared.runningApplications.map {
            DesktopApp(
                name: $0.localizedName ?? $0.bundleIdentifier ?? "pid \($0.processIdentifier)",
                pid: $0.processIdentifier, bundleID: $0.bundleIdentifier,
                isRegular: $0.activationPolicy == .regular, isHidden: $0.isHidden,
                hasOnScreenWindow: pidsWithOnScreenWindow.contains($0.processIdentifier))
        }
    }

    /// Counts normal windows (layer 0) per owner with `.optionAll`, which lists the windows of hidden apps and
    /// minimized windows too; `.optionOnScreenOnly` would miss them once an app is hidden. Needs no permission,
    /// but window titles are not readable without Screen Recording.
    private static func readWindowCountsByOwner() -> [String: Int] {
        var counts: [String: Int] = [:]
        for window in readNormalWindows(options: .optionAll) {
            guard let owner = window[kCGWindowOwnerName as String] as? String else { continue }
            counts[owner, default: 0] += 1
        }
        return counts
    }

    private static func readOwnerPIDsOfNormalWindows(options: CGWindowListOption) -> Set<Int32> {
        Set(readNormalWindows(options: options).compactMap { $0[kCGWindowOwnerPID as String] as? Int32 })
    }

    /// The windows on layer 0. The system also keeps small windows off screen (a menu bar strip, 64x64
    /// helpers), so a window counts only when both sides are at least `minimumWindowSide`.
    private static func readNormalWindows(options: CGWindowListOption) -> [[String: Any]] {
        let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.filter { window in
            guard window[kCGWindowLayer as String] as? Int == 0,
                let boundsEntry = window[kCGWindowBounds as String] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: boundsEntry as CFDictionary)
            else { return false }
            return min(bounds.width, bounds.height) >= minimumWindowSide
        }
    }

    private static func readOnScreenSystemDialogs() -> [SystemDialog] {
        chooseSystemDialogs(
            from: CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? [])
    }
}
