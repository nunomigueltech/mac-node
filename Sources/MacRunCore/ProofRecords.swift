import CryptoKit
import Foundation

/// The macOS that runs on this Mac. Its private parts, which hidden copies use, can change with any update.
struct MacOSRelease: Equatable, CustomStringConvertible {
    let version: String
    let build: String

    var description: String { "\(version) (\(build))" }

    static var current: MacOSRelease {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        var size = 0
        sysctlbyname("kern.osversion", nil, &size, nil, 0)
        var bytes = [CChar](repeating: 0, count: size)
        sysctlbyname("kern.osversion", &bytes, &size, nil, 0)
        return MacOSRelease(
            version: "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)",
            build: String(decoding: bytes.prefix { $0 != 0 }.map(UInt8.init), as: UTF8.self))
    }
}

/// What the proofs found: what a session or job has to tell, and how its copies draw menus.
struct ProofOutcome: Equatable {
    var note: String?
    var drawsMenuStandIns = false
}

/// What the proofs of one harness build found on one macOS build, kept in `<root>/live`. Two copies that start at
/// once may both prove; each file is written whole, so the last one holds.
struct ProofRecords {
    enum MenuProof: Equatable {
        case passed
        case failed(String)
    }

    static let partsDocument = "docs/private-macos-parts.md in the mac-node repository"

    let directory: URL
    let macOS: MacOSRelease
    private let harnessDigest: String

    init(directory: URL, harness: URL, macOS: MacOSRelease = .current) throws {
        self.directory = directory
        self.macOS = macOS
        harnessDigest = SHA256.hash(data: try Data(contentsOf: harness)).map { String(format: "%02x", $0) }.joined()
    }

    private var key: String { "\(harnessDigest)-\(macOS.build)" }
    private var watchdogMarker: URL { directory.appending(path: "watchdog-proven-\(key)") }
    /// Empty when the menu proof passed, else what failed.
    private var menuProofFile: URL { directory.appending(path: "menu-proof-\(key)") }

    var isWatchdogProven: Bool { FileManager.default.fileExists(atPath: watchdogMarker.path) }

    func recordWatchdogProof() throws {
        try write("", to: watchdogMarker)
    }

    /// Nil until the menus were proven or found wanting.
    var menuProof: MenuProof? {
        (try? String(contentsOf: menuProofFile, encoding: .utf8)).map { $0.isEmpty ? .passed : .failed($0) }
    }

    func recordMenuProof(problem: String?) throws {
        try write(problem ?? "", to: menuProofFile)
    }

    /// The macOS that every proof last passed on, as `MacOSRelease` describes it.
    static func findLastPassedRelease(in directory: URL) -> String? {
        try? String(contentsOf: lastPassedFile(in: directory), encoding: .utf8)
    }

    private static func lastPassedFile(in directory: URL) -> URL { directory.appending(path: "last-passed-macos") }

    /// The macOS the proofs last passed on, when it is not the one that runs now.
    private var releaseBeforeChange: String? {
        Self.findLastPassedRelease(in: directory).flatMap { $0 == macOS.description ? nil : $0 }
    }

    /// What a failed proof adds to its error.
    var changeSinceLastPass: String {
        releaseBeforeChange.map { " macOS changed from \($0) to \(macOS) since the proofs last passed." } ?? ""
    }

    /// For proofs after which copies may start: records a full pass, and says what the client has to hear. A macOS
    /// change is told once; failed menus at every start.
    func conclude() throws -> ProofOutcome {
        if case .failed(let problem) = menuProof {
            let note = "Menus in hidden copies are drawn stand-ins: the check of the private macOS parts that real "
                + "menus need failed on macOS \(macOS) (\(problem)). Tell the owner. See \(Self.partsDocument)."
            return ProofOutcome(note: note + changeSinceLastPass, drawsMenuStandIns: true)
        }
        let previous = releaseBeforeChange
        try write(macOS.description, to: Self.lastPassedFile(in: directory))
        return ProofOutcome(
            note: previous.map {
                "macOS changed from \($0) to \(macOS). The checks of the hidden copy passed. A small red square may "
                    + "have flashed at the bottom left of the Mac's screen; that is expected. Look at one picture of "
                    + "an open menu."
            })
    }

    private func write(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file, options: .atomic)
    }
}
