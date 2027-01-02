#if !CATALYST
import AppKit
import SwiftUI
import XCDriverCore

/// Whether Tab reaches buttons in this copy. AppKit can report keyboard navigation as on while SwiftUI, which reads it
/// on a path of its own, still skips its buttons, so each is tried. The proof's copy is thrown away, so the test
/// controls take the place of the app's content in its window, which the harness keeps transparent: SwiftUI gives no
/// focus in a window that is not ordered in.
@MainActor
enum KeyboardProof {
    private static let settleSeconds: TimeInterval = 0.5
    /// How long after Tab the focus may take to arrive, so that a busy main thread is not taken for a macOS change.
    nonisolated private static let focusWaitSeconds: TimeInterval = 5
    private static let focusPollSeconds: TimeInterval = 0.05
    nonisolated private static let buttonIdentifier = "harness.keyboard-proof"

    /// Ends the process with what it found. Without the app's window it proves nothing.
    static func prove(in window: NSWindow?) {
        guard let window else {
            say("PROVE keyboard skipped: no window")
            return end(with: 93)
        }
        guard NSApp.isFullKeyboardAccessEnabled else { return finish(.offInAppKit) }
        // The test controls resize the window, and that must not replace the frame the app saved for it.
        window.setFrameAutosaveName("")
        window.makeKey()
        tryAppKitButton(in: window) { reachesAppKitButton in
            guard reachesAppKitButton else { return finish(.noAppKitButton) }
            trySwiftUIButton(in: window) { reachesSwiftUIButton in
                finish(reachesSwiftUIButton ? nil : .noSwiftUIButton)
            }
        }
    }

    private static func finish(_ problem: KeyboardNavigation.Problem?) {
        say(problem.map { "PROVE keyboard failed: \($0.rawValue)" } ?? "PROVE keyboard passed")
        end(with: problem == nil ? 0 : 93)
    }

    private static func end(with status: Int32) {
        proofFinished = true
        _exit(status)
    }

    private static func tryAppKitButton(in window: NSWindow, _ done: @escaping (Bool) -> Void) {
        let content = NSView(frame: window.frame)
        let field = NSTextField(frame: NSRect(x: 20, y: 70, width: 200, height: 24))
        let button = NSButton(title: "Proof", target: nil, action: nil)
        button.frame = NSRect(x: 20, y: 20, width: 100, height: 32)
        content.addSubview(field)
        content.addSubview(button)
        window.contentView = content
        window.recalculateKeyViewLoop()
        window.makeFirstResponder(field)
        pressTab()
        awaitFocus({ window.firstResponder === button }, done)
    }

    /// Reads the focus as `ui_tree` does.
    private static func trySwiftUIButton(in window: NSWindow, _ done: @escaping (Bool) -> Void) {
        window.contentView = NSHostingView(rootView: ProofForm())
        Harness.switchOnAccessibility()
        Server.shared.after(settleSeconds) {
            MainActor.assumeIsolated {
                guard let field = window.contentView.flatMap(findTextField) else { return done(false) }
                window.makeFirstResponder(field)
                pressTab()
                awaitFocus(isSwiftUIButtonFocused, done)
            }
        }
    }

    private static func isSwiftUIButtonFocused() -> Bool {
        let elements = Elements.read()
        let nodes = elements.roots.flatMap { $0.flattened() }
        return zip(nodes, elements.facts()).contains { $0.identifier == buttonIdentifier && $1.focused }
    }

    /// Calls `done` with true once the focus is there, and with false when it is not there in time.
    private static func awaitFocus(
        _ hasFocus: @escaping @MainActor () -> Bool, remainingSeconds: TimeInterval = focusWaitSeconds,
        _ done: @escaping (Bool) -> Void
    ) {
        Server.shared.after(focusPollSeconds) {
            MainActor.assumeIsolated {
                if hasFocus() { return done(true) }
                guard remainingSeconds > 0 else { return done(false) }
                awaitFocus(hasFocus, remainingSeconds: remainingSeconds - focusPollSeconds, done)
            }
        }
    }

    private static func findTextField(in view: NSView) -> NSTextField? {
        view as? NSTextField ?? view.subviews.lazy.compactMap(findTextField).first
    }

    /// As `press_key tab` does.
    private static func pressTab() {
        let events = Server.shared.makeKeyEvents("\t", code: 48, modifiers: [], composesWithDeadKey: true)
        events.forEach(Server.shared.post)
    }

    private struct ProofForm: View {
        @State private var text = ""

        var body: some View {
            VStack {
                TextField("Proof", text: $text)
                // Drawn by SwiftUI alone, with no AppKit button behind it.
                Button("Proof") {}.buttonStyle(.plain).accessibilityIdentifier(KeyboardProof.buttonIdentifier)
            }
        }
    }
}
#endif
