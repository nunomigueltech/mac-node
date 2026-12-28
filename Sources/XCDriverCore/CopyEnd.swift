import Darwin

/// Why a hidden copy ended by itself, as far as the harness inside it said before it ended.
public enum CopyEnd {
    /// The most memory a copy may hold.
    public static let memoryLimitBytes: UInt64 = 1_000_000_000

    /// What the harness logs, after `HARNESS`, when it ends a copy over the limit; its footprint follows.
    public static let memoryMarker = "END footprint "

    /// The line written into a harness log as a copy starts: the log outlives the copy, so it may hold earlier ones.
    public static let startLine = "HARNESS copy start"

    /// The signals of a crash, the ones that the harness catches.
    private static let crashSignals = [SIGTRAP, SIGILL, SIGABRT, SIGSEGV, SIGBUS, SIGFPE, SIGSYS]

    /// Whether `exit` (`exit <code>` or `signal <number>`) is that of an app that crashed. The harness turns a crash
    /// into exit 91, so that macOS reports none; a crash signal ends a copy only where the harness could not catch it.
    /// Any other signal, SIGKILL among them, is something ending the copy, not a crash.
    public static func isCrash(_ exit: String) -> Bool {
        exit == "exit 91" || crashSignals.contains { exit == "signal \($0)" }
    }

    /// What the copy that started last wrote: one log file may hold several copies.
    public static func lines(ofLastCopyIn log: String) -> ArraySlice<Substring> {
        let lines = log.split(separator: "\n")
        // A suffix, because an earlier copy may have ended in the middle of a line.
        return lines[(lines.lastIndex { $0.hasSuffix(startLine) } ?? lines.startIndex)...]
    }

    /// What the caller is told, or nil when the log names no reason since the last copy started.
    public static func explanation(ofHarnessLog log: String) -> String? {
        let prefix = "HARNESS " + memoryMarker
        guard let line = lines(ofLastCopyIn: log).last(where: { $0.hasPrefix(prefix) }),
            let footprint = UInt64(line.dropFirst(prefix.count))
        else { return nil }
        return "The hidden copy of the app was ended for its memory: it held \(footprint / 1_000_000) MB, over the "
            + "limit of \(memoryLimitBytes / 1_000_000) MB. A smaller window, out of full screen, holds less"
    }
}
