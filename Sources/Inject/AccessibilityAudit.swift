import AppKit
import UICore
import XCDriverCore

/// One audit of the copy: `AuditEngine` runs it, and this hears its findings. An audit that does not complete, or
/// that could not look at what it should, is an error and never a clean result.
@MainActor
enum AccessibilityAudit {
    private static let limitSeconds: TimeInterval = 60

    static func run(types: [String], _ done: @escaping (Result<[AuditFinding], Error>) -> Void) {
        do {
            let engine = try AuditEngine.load()
            guard let picture = Picture.image() else { throw makeAuditError("the app has no window to look at") }
            AuditCapture.picture = picture
            AuditCapture.frame = Picture.canvas
            AuditCapture.unanswered = []
            AuditEngine.hasAskedForTarget = false
            let listener = AuditListener(engine)
            // The copy answers its own accessibility calls on the thread that makes them, and AppKit must be on main.
            let auditer = try engine.start(types: types, delegate: listener)
            waitForCompletion(of: listener, auditer, until: Date(timeIntervalSinceNow: limitSeconds), done)
        } catch {
            done(.failure(error))
        }
    }

    private static func waitForCompletion(
        of listener: AuditListener, _ auditer: NSObject, until end: Date,
        _ done: @escaping (Result<[AuditFinding], Error>) -> Void
    ) {
        if listener.isComplete { return done(Result { try findings(of: listener) }) }
        guard Date() < end else {
            return done(.failure(makeAuditError("the audit did not complete within \(Int(limitSeconds)) s")))
        }
        Server.shared.after(0.05) { waitForCompletion(of: listener, auditer, until: end, done) }
    }

    private static func findings(of listener: AuditListener) throws -> [AuditFinding] {
        AuditCapture.picture = nil
        guard AuditEngine.hasAskedForTarget else { throw makeAuditError("the engine did not look at the copy") }
        if let problem = listener.problems.first { throw makeAuditError(problem) }
        if let capture = AuditCapture.unanswered.first {
            throw makeAuditError("it could not be given a picture of \(capture)")
        }
        return listener.findings
    }
}

/// The engine's delegate.
private final class AuditListener: NSObject {
    private let engine: AuditEngine
    private(set) var findings: [AuditFinding] = []
    /// What of the engine's reports could not be read.
    private(set) var problems: [String] = []
    private(set) var isComplete = false

    init(_ engine: AuditEngine) { self.engine = engine }

    @objc(auditer:didEncounterIssue:) func encountered(_ auditer: NSObject, _ issue: NSObject) {
        for key in ["auditElement", "elementRect", "auditTestType"] where !issue.responds(to: NSSelectorFromString(key)) {
            return problems.append("an issue of the engine has no \(key)")
        }
        let element = issue.value(forKey: "auditElement") as? NSObject
        // The element's own frame, by which the test finds it: the engine's rect can be a part of the element, as
        // around text it saw in a picture. A popover's window has only the former.
        var rect = read("accessibilityFrame", of: read("axfUIElement", of: element) as? NSObject) as? NSValue
        if rect?.rectValue.isEmpty != false { rect = issue.value(forKey: "elementRect") as? NSValue }
        let frame = rect?.rectValue ?? .zero
        findings.append(AuditFinding(
            type: issue.value(forKey: "auditTestType").map { "\($0)" } ?? "",
            summary: engine.describe(issue, with: "shortDescriptionForAuditIssue:"),
            details: engine.describe(issue, with: "longDescriptionForAuditIssue:"),
            identifier: read("accessibilityIdentifier", of: element) as? String ?? "",
            frame: frame.isEmpty ? nil : MainActor.assumeIsolated { Elements.topLeftFrame(of: frame) }))
    }

    @objc(auditer:didCompleteWithResults:) func completed(_ auditer: NSObject, _ results: AnyObject?) {
        isComplete = true
    }

    /// The engine sends its log to every delegate, so this has to be here.
    @objc(auditer:didAppendLogWithMessage:) func appended(_ auditer: NSObject, _ message: AnyObject?) {}

    private func read(_ key: String, of object: NSObject?) -> Any? {
        guard let object, object.responds(to: NSSelectorFromString(key)) else { return nil }
        return object.value(forKey: key)
    }
}
