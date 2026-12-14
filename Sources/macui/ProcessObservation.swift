import AppKit
import UICore

enum ProcessObservation {
    /// The running application with this pid, or nil when there is none (or it has terminated).
    static func observe(pid: Int32) -> ObservedProcess? {
        guard let application = NSRunningApplication(processIdentifier: pid), !application.isTerminated else {
            return nil
        }
        return ObservedProcess(
            pid: pid,
            bundleID: application.bundleIdentifier,
            executablePath: application.executableURL?.resolvingSymlinksInPath().path)
    }
}
