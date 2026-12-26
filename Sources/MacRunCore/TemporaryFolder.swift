import Foundation

/// The temp folders mac-run gives the tools it runs, one per exclusive resource, so two running jobs never share
/// one. `DIRHELPER_USER_DIR_SUFFIX` in a process's environment moves its user temp folder to
/// `<user temp folder>/<suffix>/`; `TMPDIR` does not. Apple does not document the variable, and sandboxed
/// processes ignore it. macOS does not let builder remove such a folder, only its contents, so the names are
/// fixed and reused.
enum TemporaryFolder: String {
    // The names are short because tools put sockets such as `<temp folder>/<UUID>.sock` in these folders, and a
    // Unix socket path holds at most 104 bytes.

    /// For work under the `build` lock.
    case build = "mn-b"
    /// For macOS test runs and XCTest driver sessions, which hold `mac-desktop`.
    case desktop = "mn-d"
    /// For the package test run that holds `package-slot-1`.
    case packageSlot1 = "mn-p"
    /// For the package test run that holds `package-slot-2`.
    case packageSlot2 = "mn-q"

    static let suffixVariable = "DIRHELPER_USER_DIR_SUFFIX"

    /// `TEST_RUNNER_` is how `xcodebuild` hands a variable on to the test processes.
    var environment: [String: String] {
        [Self.suffixVariable: rawValue, "TEST_RUNNER_\(Self.suffixVariable)": rawValue]
    }

    /// Deletes what is in the folder, which only the holder of the folder's lock may do. A folder that no tool
    /// has created yet is empty.
    func empty(in userTemporaryDirectory: URL) throws {
        let folder = userTemporaryDirectory.appending(path: rawValue, directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        try ConfinedDeletion(folder: rawValue, below: userTemporaryDirectory).deleteContentsOfRoot()
    }
}

// MARK: - In a job

extension JobExecution {
    /// Empties the folder and makes the tools run from now on write to it. Only with the folder's lock held. A
    /// development root claims none: the folders are the user's, shared with the installed mac-run's jobs.
    func claimTemporaryFolder(_ folder: TemporaryFolder) {
        guard !paths.isDevelopmentRoot else { return }
        temporaryFolder = folder
        emptyTemporaryFolder()
    }

    /// Empties the claimed folder, before its lock is released.
    func releaseTemporaryFolder() {
        emptyTemporaryFolder()
        temporaryFolder = nil
    }

    private func emptyTemporaryFolder() {
        guard let temporaryFolder else { return }
        attempt("empty the temporary folder \(temporaryFolder.rawValue)") {
            try temporaryFolder.empty(in: paths.userTemporaryDirectory)
        }
    }
}
