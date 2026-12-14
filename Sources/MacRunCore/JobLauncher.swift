import Foundation

public enum JobLauncherError: Error, CustomStringConvertible {
    case homeDirectoryUnknown(userID: uid_t)
    case spawnFailed(executablePath: String, errorCode: Int32)

    public var description: String {
        switch self {
        case .homeDirectoryUnknown(let userID):
            "Cannot start the job runner: user \(userID) has no home directory"
        case .spawnFailed(let executablePath, let errorCode):
            "Cannot start the job runner \(executablePath): \(String(cString: strerror(errorCode)))"
        }
    }
}

/// Runs each job as a detached process: its own session leader, so it survives the SSH connection
/// that submitted it. launchd is deliberately not used: jobs bootstrapped into the GUI domain are
/// denied access to the external build volume by macOS privacy protection (TCC), while processes
/// started from an SSH session keep it.
public struct JobLauncher: Sendable {
    private static let runnerPath = "/usr/bin:/bin:/usr/sbin:/sbin"
    private static let nullDevicePath = "/dev/null"
    private static let rootDirectoryPath = "/"

    private let store: JobStore

    public init(store: JobStore) {
        self.store = store
    }

    /// Starts `executablePath run-job <id>` and records its pid in `runner.pid`. Does not wait for it.
    public func launch(_ id: JobID, executablePath: String) throws {
        let files = store.files(for: id)
        let environment = ["PATH=\(Self.runnerPath)", "HOME=\(try homeDirectoryPath())"]
        let processID = try spawnDetached(
            executablePath: executablePath,
            arguments: [executablePath, "run-job", id.rawValue],
            environment: environment,
            logPath: files.log.path
        )
        try Data(String(processID).utf8).write(to: files.runnerPID, options: .atomic)
    }

    /// Sends `signal` to the whole process group of the job's runner (runner, xcodebuild and children).
    /// Returns whether a signal was sent. Only a runner that holds its runner lock is signalled, so a
    /// pid that was reused after the runner exited is never hit.
    @discardableResult
    public func stop(_ id: JobID, signal: Int32 = SIGTERM) throws -> Bool {
        guard let runnerProcessID = readRunnerProcessID(of: id),
            LockAcquisition.isHeld(store.runnerLock(for: id))
        else { return false }

        if kill(-runnerProcessID, signal) == 0 { return true }
        if errno == ESRCH { return false }
        throw NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(errno),
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Cannot signal runner process group \(runnerProcessID): \(String(cString: strerror(errno)))"
            ]
        )
    }

    private func readRunnerProcessID(of id: JobID) -> pid_t? {
        guard let text = try? String(contentsOf: store.files(for: id).runnerPID, encoding: .utf8),
            let processID = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
            processID > 1
        else { return nil }
        return processID
    }

    private func homeDirectoryPath() throws -> String {
        let userID = getuid()
        guard let entry = getpwuid(userID), let home = entry.pointee.pw_dir else {
            throw JobLauncherError.homeDirectoryUnknown(userID: userID)
        }
        return String(cString: home)
    }

    private func spawnDetached(
        executablePath: String,
        arguments: [String],
        environment: [String],
        logPath: String
    ) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // CLOEXEC_DEFAULT keeps every descriptor of this process out of the runner except the three set below.
        // The runner starts with default signal dispositions and an empty mask, whatever the caller had,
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
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, Self.nullDevicePath, O_RDONLY, 0)
        posix_spawn_file_actions_addopen(
            &fileActions, STDOUT_FILENO, logPath, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        posix_spawn_file_actions_adddup2(&fileActions, STDOUT_FILENO, STDERR_FILENO)
        posix_spawn_file_actions_addchdir(&fileActions, Self.rootDirectoryPath)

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
            throw JobLauncherError.spawnFailed(executablePath: executablePath, errorCode: spawnResult)
        }
        return processID
    }
}
