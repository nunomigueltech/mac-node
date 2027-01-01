import AppKit
import UICore
import XCDriverCore

/// One audit of the copy: `AuditEngine` runs it, and this hears its findings. An audit that does not complete, or
/// that could not look at what it should, is an error and never a clean result.
@MainActor
enum AccessibilityAudit {
    private static let limitSeconds: TimeInterval = 60
    /// A fade can look the same twice in a row at its slow end, so a picture is at rest only after this long.
    private static let restSeconds: TimeInterval = 0.3
    private static let restLimitSeconds: TimeInterval = 2
    /// The listener and auditer of an audit that never completed: the engine still runs, and still calls them.
    private static var abandoned: [AnyObject] = []

    struct Outcome {
        let findings: [AuditFinding]
        /// What was not checked, in words.
        let skipped: [String]
    }

    /// What the audit has to live up to, noted as it starts.
    private struct Asked {
        let isContrastChecked: Bool
        let windowFrames: [Int: NSRect]
        let isTextShown: Bool
    }

    static func run(types: [String], _ done: @escaping (Result<Outcome, Error>) -> Void) {
        // Only contrast is judged from the picture.
        guard types.contains(ContrastCheck.auditType) else { return start(types: types, done) }
        waitForPictureToRest(until: Date(timeIntervalSinceNow: restLimitSeconds)) { isStillChanging in
            guard isStillChanging else { return start(types: types, done) }
            let note = "any later state: the picture was still changing after \(Int(restLimitSeconds)) s, "
                + "and was judged as it was"
            start(types: types) { result in
                done(result.map { Outcome(findings: $0.findings, skipped: $0.skipped + [note]) })
            }
        }
    }

    /// A picture that never rests, as with a spinner, is still audited, as it is when the limit is reached.
    private static func waitForPictureToRest(
        until end: Date, last: Data? = nil, since: Date = Date(), _ done: @escaping (_ isStillChanging: Bool) -> Void
    ) {
        guard let pixels = Picture.image()?.dataProvider?.data as Data? else { return done(false) }
        let restingSince = pixels == last ? since : Date()
        if Date().timeIntervalSince(restingSince) >= restSeconds { return done(false) }
        guard Date() < end else { return done(true) }
        Server.shared.after(0.1) { waitForPictureToRest(until: end, last: pixels, since: restingSince, done) }
    }

    private static func start(types: [String], _ done: @escaping (Result<Outcome, Error>) -> Void) {
        do {
            guard abandoned.isEmpty else {
                throw makeAuditError("an earlier audit of it did not complete and still runs: start the app again")
            }
            let engine = try AuditEngine.load()
            // Without the cursor, which would lie over what the engine judges.
            guard let picture = Picture.image(showsCursor: false) else {
                throw makeAuditError("the app has no window to look at")
            }
            let asked = Asked(
                isContrastChecked: types.contains(ContrastCheck.auditType), windowFrames: Picture.windowFrames,
                isTextShown: isTextShown())
            AuditCapture.start(with: picture, frame: Picture.canvas)
            AuditEngine.hasAskedForTarget = false
            let listener = AuditListener(engine)
            // The copy answers its own accessibility calls on the thread that makes them, and AppKit must be on main.
            let auditer = try engine.start(types: types, delegate: listener)
            waitForCompletion(of: listener, auditer, asked, until: Date(timeIntervalSinceNow: limitSeconds), done)
        } catch {
            done(.failure(error))
        }
    }

    private static func waitForCompletion(
        of listener: AuditListener, _ auditer: NSObject, _ asked: Asked, until end: Date,
        _ done: @escaping (Result<Outcome, Error>) -> Void
    ) {
        if listener.isComplete { return done(Result { try outcome(of: listener, asked) }) }
        guard Date() < end else {
            abandoned = [listener, auditer]
            return done(.failure(makeAuditError("the audit did not complete within \(Int(limitSeconds)) s")))
        }
        Server.shared.after(0.05) { waitForCompletion(of: listener, auditer, asked, until: end, done) }
    }

    private static func isTextShown() -> Bool {
        Elements.read().roots.flatMap { $0.flattened() }.contains { node in
            let text: String = node.value ?? node.label ?? ""
            return node.role == "AXStaticText" && !text.isEmpty && node.frame.width > 0 && node.frame.height > 0
        }
    }

    private static func outcome(of listener: AuditListener, _ asked: Asked) throws -> Outcome {
        AuditCapture.picture = nil
        guard AuditEngine.hasAskedForTarget else { throw makeAuditError("the engine did not look at the copy") }
        if let problem = listener.problems.first { throw makeAuditError(problem) }
        if let capture = AuditCapture.unanswered.first {
            throw makeAuditError("it could not be given a picture of \(capture)")
        }
        guard Picture.windowFrames == asked.windowFrames else {
            throw makeAuditError("a window opened, closed or moved while it ran, so its picture was out of date: audit again")
        }
        let skipped = AuditCapture.skipped.map { rect in
            let frame = Elements.topLeftFrame(of: rect)
            return "the contrast at \(Int(frame.x)),\(Int(frame.y)) \(Int(frame.width))x\(Int(frame.height)): "
                + "it lies outside the app's windows"
        }
        if asked.isContrastChecked,
            let problem = ContrastCheck.findProblem(
                answeredPictures: AuditCapture.answered, skippedPictures: skipped.count, isTextShown: asked.isTextShown)
        {
            throw makeAuditError(problem)
        }
        return Outcome(findings: listener.findings, skipped: skipped)
    }
}

/// The engine's delegate.
private final class AuditListener: NSObject {
    private let engine: AuditEngine
    private(set) var findings: [AuditFinding] = []
    /// What of the engine's reports could not be read or does not add up.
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
        let type = issue.value(forKey: "auditTestType").map { "\($0)" } ?? ""
        findings.append(AuditFinding(
            type: type,
            summary: engine.describe(issue, with: "shortDescriptionForAuditIssue:"),
            details: ContrastCheck.noteCutText(
                in: engine.describe(issue, with: "longDescriptionForAuditIssue:"), type: type,
                elementFrame: frame, pictureFrame: AuditCapture.frame),
            identifier: read("accessibilityIdentifier", of: element) as? String ?? "",
            frame: frame.isEmpty ? nil : MainActor.assumeIsolated { Elements.topLeftFrame(of: frame) }))
    }

    /// `results` is what the engine says it did: its categories of checks, each with the cases it ran.
    @objc(auditer:didCompleteWithResults:) func completed(_ auditer: NSObject, _ results: AnyObject?) {
        isComplete = true
        if let problem = findProblem(in: results) { problems.append(problem) }
    }

    /// An audit that ran nothing, or whose findings did not all arrive, must not pass as clean.
    private func findProblem(in results: AnyObject?) -> String? {
        guard let categories = results as? [NSObject], !categories.isEmpty else { return "the engine ran no checks" }
        var issueCount = 0
        for category in categories {
            guard let cases = read("caseResults", of: category) as? [NSObject], !cases.isEmpty,
                let count = read("issueCount", of: category) as? Int
            else { return "the engine does not say what its checks did" }
            issueCount += count
        }
        return issueCount == findings.count ? nil
            : "the engine counts \(issueCount) findings, and \(findings.count) arrived"
    }

    /// The engine sends its log to every delegate, so this has to be here.
    @objc(auditer:didAppendLogWithMessage:) func appended(_ auditer: NSObject, _ message: AnyObject?) {}

    private func read(_ key: String, of object: NSObject?) -> Any? {
        guard let object, object.responds(to: NSSelectorFromString(key)) else { return nil }
        return object.value(forKey: key)
    }
}
