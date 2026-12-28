import Foundation

public enum DetachedProcessError: Error, CustomStringConvertible {
    case homeDirectoryUnknown(userID: uid_t)
    case spawnFailed(executablePath: String, errorCode: Int32)

    public var description: String {
        switch self {
        case .homeDirectoryUnknown(let userID):
            "Cannot start a detached process: user \(userID) has no home directory"
        case .spawnFailed(let executablePath, let errorCode):
            "Cannot start \(executablePath): \(String(cString: strerror(errorCode)))"
        }
    }
}

/// Starts a process as its own session leader, so it survives the SSH connection that started it, and
/// signals it later. launchd is deliberately not used: jobs bootstrapped into the GUI domain are
/// denied access to the external build volume by macOS privacy protection (TCC), while processes
/// started from an SSH session keep it. Used by job runners and session keepers.
public enum DetachedProcess {
    private static let searchPath = "/usr/bin:/bin:/usr/sbin:/sbin"
    private static let rootDirectoryPath = "/"

    /// A minimal environment: the SSH client's variables must not reach the detached process.
    public static func makeEnvironment() throws -> [String] {
        let userID = getuid()
        guard let entry = getpwuid(userID), let home = entry.pointee.pw_dir else {
            throw DetachedProcessError.homeDirectoryUnknown(userID: userID)
        }
        var environment = ["PATH=\(searchPath)", "HOME=\(String(cString: home))"]
        #if DEBUG
            // A development build's keeper must work on the same development root as the mac-run that started it.
            environment += ProcessInfo.processInfo.environment
                .filter { $0.key.hasPrefix("MACNODE_DEV_") }.map { "\($0.key)=\($0.value)" }
        #endif
        return environment
    }

    /// Starts `executablePath` with `arguments` (`arguments[0]` is its argv[0]), stdin from `standardInputPath` and
    /// stdout appended to `logPath`, and stderr too unless it has a file of its own. Does not wait for it.
    public static func spawn(
        executablePath: String,
        arguments: [String],
        environment: [String],
        logPath: String,
        standardInputPath: String = "/dev/null",
        standardErrorPath: String? = nil
    ) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // CLOEXEC_DEFAULT keeps every descriptor of this process out of the child except the three set below.
        // The child starts with default signal dispositions and an empty mask, whatever the caller had,
        // so that cancelling it with SIGTERM always works.
        var noBlockedSignals = sigset_t()
        sigemptyset(&noBlockedSignals)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attributes, &noBlockedSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        posix_spawnattr_setflags(&attributes, Int16(flags))

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, standardInputPath, O_RDONLY, 0)
        posix_spawn_file_actions_addopen(
            &fileActions, STDOUT_FILENO, logPath, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        if let standardErrorPath {
            posix_spawn_file_actions_addopen(
                &fileActions, STDERR_FILENO, standardErrorPath, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        } else {
            posix_spawn_file_actions_adddup2(&fileActions, STDOUT_FILENO, STDERR_FILENO)
        }
        posix_spawn_file_actions_addchdir(&fileActions, rootDirectoryPath)

        let argumentPointers = arguments.map { strdup($0) } + [nil]
        let environmentPointers = environment.map { strdup($0) } + [nil]
        defer {
            argumentPointers.forEach { free($0) }
            environmentPointers.forEach { free($0) }
        }

        var processID: pid_t = 0
        let spawnResult = posix_spawn(
            &processID, executablePath, &fileActions, &attributes, argumentPointers, environmentPointers)
        guard spawnResult == 0 else {
            throw DetachedProcessError.spawnFailed(executablePath: executablePath, errorCode: spawnResult)
        }
        return processID
    }

    /// The pid a launcher recorded in `file`; nil when the file is missing or holds no pid, or one that could be
    /// the kernel or init. Throws when the file is there and cannot be read.
    public static func readProcessID(from file: URL) throws -> pid_t? {
        let text: String
        do {
            text = try String(contentsOf: file, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        guard let processID = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
            processID > 1
        else { return nil }
        return processID
    }

    /// Sends `signal` to the whole process group led by `processID`. Returns whether a signal was sent;
    /// a group that no longer exists is not an error.
    public static func signalGroup(of processID: pid_t, signal: Int32) throws -> Bool {
        if kill(-processID, signal) == 0 { return true }
        if errno == ESRCH { return false }
        throw NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(errno),
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Cannot signal process group \(processID): \(String(cString: strerror(errno)))"
            ]
        )
    }
}
