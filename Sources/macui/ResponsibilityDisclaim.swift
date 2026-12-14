import Foundation

/// macOS attributes the privacy permissions (TCC) of a process started over SSH to sshd-keygen-wrapper.
/// Re-running macui with the "responsibility" disclaimed makes TCC check macui's own Accessibility and
/// Screen Recording grants. Every failure here is non-fatal: macui carries on in this process and
/// `permissions` reports "inherited".
enum ResponsibilityDisclaim {
    private static let environmentKey = "MACUI_DISCLAIMED"
    private static let symbolName = "responsibility_spawnattrs_setdisclaim"

    private typealias SetDisclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32

    static var isDisclaimed: Bool { ProcessInfo.processInfo.environment[environmentKey] == "1" }

    /// Returns when the disclaimed copy could not be started; otherwise exits with that copy's status.
    static func reexecuteDisclaimedIfNeeded() {
        guard !isDisclaimed, let executablePath = currentExecutablePath() else { return }
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), symbolName) else { return }  // RTLD_DEFAULT
        let setDisclaim = unsafeBitCast(symbol, to: SetDisclaim.self)

        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return }
        defer { posix_spawnattr_destroy(&attributes) }
        guard setDisclaim(&attributes, 1) == 0 else { return }

        var environment = ProcessInfo.processInfo.environment
        environment[environmentKey] = "1"
        let argumentPointers = ([executablePath] + CommandLine.arguments.dropFirst()).map { strdup($0) } + [nil]
        let environmentPointers = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argumentPointers.forEach { free($0) }
            environmentPointers.forEach { free($0) }
        }

        var childProcessID: pid_t = 0
        guard posix_spawn(&childProcessID, executablePath, nil, &attributes, argumentPointers, environmentPointers) == 0
        else { return }
        exit(waitForExitCode(of: childProcessID))
    }

    private static func waitForExitCode(of processID: pid_t) -> Int32 {
        var status: Int32 = 0
        while waitpid(processID, &status, 0) == -1 {
            if errno != EINTR { return 70 }
        }
        let terminatingSignal = status & 0x7f
        return terminatingSignal == 0 ? (status >> 8) & 0xff : 128 + terminatingSignal
    }

    private static func currentExecutablePath() -> String? {
        var bufferSize: UInt32 = 0
        _NSGetExecutablePath(nil, &bufferSize)
        var buffer = [CChar](repeating: 0, count: Int(bufferSize))
        guard _NSGetExecutablePath(&buffer, &bufferSize) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
