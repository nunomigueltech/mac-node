/// Why a hidden copy ended by itself, as far as the harness inside it said before it ended.
public enum CopyEnd {
    /// The most memory a copy may hold.
    public static let memoryLimitBytes: UInt64 = 1_000_000_000

    /// What the harness logs, after `HARNESS`, when it ends a copy over the limit; its footprint follows.
    public static let memoryMarker = "END footprint "

    /// What the caller is told, or nil when the log names no reason.
    public static func explanation(ofHarnessLog log: String) -> String? {
        let prefix = "HARNESS " + memoryMarker
        guard let line = log.split(separator: "\n").last(where: { $0.hasPrefix(prefix) }),
            let footprint = UInt64(line.dropFirst(prefix.count))
        else { return nil }
        return "The hidden copy of the app was ended for its memory: it held \(footprint / 1_000_000) MB, over the "
            + "limit of \(memoryLimitBytes / 1_000_000) MB. End the session and start a new one; a smaller window, "
            + "out of full screen, holds less"
    }
}
