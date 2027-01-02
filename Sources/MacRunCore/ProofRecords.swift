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

    private var keyboardMarker: URL { directory.appending(path: "keyboard-navigation-proven-\(key)") }

    var isKeyboardNavigationProven: Bool { FileManager.default.fileExists(atPath: keyboardMarker.path) }

    func recordKeyboardNavigationProof() throws {
        try write("", to: keyboardMarker)
    }

    var isWatchdogProven: Bool { FileManager.default.fileExists(atPath: watchdogMarker.path) }

    func recordWatchdogProof() throws {
        try write("", to: watchdogMarker)
    }

    /// Nil until the menus were proven or found wanting.
    var menuProof: MenuProof? {
        (try? String(contentsOf: menuProofFile, encoding: .utf8)).map { $0.isEmpty ? .passed : .failed($0) }
    }

    /// Only `.passed` draws real menus: without a record, or with one that cannot be read, they are stand-ins.
    var drawsMenuStandIns: Bool { menuProof != .passed }

    /// A failure never replaces a pass of the same harness and macOS build.
    func recordMenuProof(problem: String?) throws {
        if problem != nil, menuProof == .passed { return }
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

    /// Proves the setup that will launch. Until the menus of this harness and macOS build have passed, the copies
    /// run without their hooks, so a crash in those cannot stop every start; after a pass the block is proven again,
    /// with the hooks. The outcome follows what was proven here: another start may record a pass at any moment.
    func proveSetup(
        block: (_ drawsMenuStandIns: Bool) throws -> Void, menus: () throws -> String?
    ) rethrows -> ProofOutcome {
        let provedStandIns = drawsMenuStandIns
        try block(provedStandIns)
        var unfinished: String?
        if menuProof == nil { unfinished = try menus() }
        let proof = provedStandIns ? menuProof : .passed
        if provedStandIns, proof == .passed { try block(false) }
        return conclude(proof, unfinished: unfinished)
    }

    /// What the client has to hear after proofs that let copies start: a macOS change once, menus that are
    /// stand-ins at every start. `unfinished` says why the menu proof of this start found nothing out.
    private func conclude(_ proof: MenuProof?, unfinished: String?) -> ProofOutcome {
        let problem: String
        switch proof {
        case .passed:
            return ProofOutcome(
                note: releaseBeforeChange.map {
                    "macOS changed from \($0) to \(macOS). The checks of the hidden copy passed. A small red square "
                        + "may have flashed at the bottom left of the Mac's screen; that is expected. Look at one "
                        + "picture of an open menu."
                })
        case .failed(let failure):
            problem = "the check of the private macOS parts that real menus need failed on macOS \(macOS) "
                + "(\(failure)). Tell the owner."
        case nil:
            problem = "the check of real menus did not finish on macOS \(macOS) "
                + "(\(unfinished ?? "no result was recorded")). The next start tries again; tell the owner if this "
                + "keeps happening."
        }
        let note = "Menus in hidden copies are drawn stand-ins: \(problem) See \(Self.partsDocument)."
        return ProofOutcome(note: note + changeSinceLastPass, drawsMenuStandIns: true)
    }

    /// Called once a copy or a job got as far as handing its note on, so that a macOS change is not forgotten by a
    /// start that fails.
    func recordPassedRelease() throws {
        guard menuProof == .passed else { return }
        try write(macOS.description, to: Self.lastPassedFile(in: directory))
    }

    private func write(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file, options: .atomic)
    }
}
