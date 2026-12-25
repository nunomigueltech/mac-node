import AppKit
import ObjectiveC

// What text input can reach outside the process. The window block does not cover UI another process draws
// (Look Up, the character palette, dictation, sharing) or shared stores (find and drag pasteboards, learned words).

@MainActor
func blockTextExits() {
    func record(_ what: String) { say("BLOCKED \(what)") }
    var missing: [String] = []
    func put(_ cls: AnyClass, _ name: String, _ block: Any) { if !replace(cls, name, block) { missing.append("\(cls).\(name)") } }

    put(NSView.self, "showDefinitionForAttributedString:atPoint:", { (_: AnyObject, text: NSAttributedString?, _: NSPoint) in
        record("lookup '\(text?.string ?? "")'")
    } as @convention(block) (AnyObject, NSAttributedString?, NSPoint) -> Void)
    put(NSView.self, "showDefinitionForAttributedString:range:options:baselineOriginProvider:",
        { (_: AnyObject, text: NSAttributedString?, range: NSRange, _: AnyObject?, _: AnyObject?) in
            let string = (text?.string ?? "") as NSString
            record("lookup '\(NSMaxRange(range) <= string.length ? string.substring(with: range) : string as String)'")
        } as @convention(block) (AnyObject, NSAttributedString?, NSRange, AnyObject?, AnyObject?) -> Void)
    put(NSApplication.self, "orderFrontCharacterPalette:", { (_: AnyObject, _: AnyObject?) in record("character palette") } as @convention(block) (AnyObject, AnyObject?) -> Void)
    replace(NSApplication.self, "startDictation:", { (_: AnyObject, _: AnyObject?) in record("dictation") } as @convention(block) (AnyObject, AnyObject?) -> Void)
    put(NSSharingServicePicker.self, "showRelativeToRect:ofView:preferredEdge:", { (_: AnyObject, _: NSRect, _: AnyObject?, _: Int) in
        record("share picker")
    } as @convention(block) (AnyObject, NSRect, AnyObject?, Int) -> Void)
    // Never teach the writer's dictionary or the system's correction history.
    put(NSSpellChecker.self, "learnWord:", { (_: AnyObject, _: AnyObject?) in record("learn word") } as @convention(block) (AnyObject, AnyObject?) -> Void)
    put(NSSpellChecker.self, "unlearnWord:", { (_: AnyObject, _: AnyObject?) in record("unlearn word") } as @convention(block) (AnyObject, AnyObject?) -> Void)
    put(NSSpellChecker.self, "recordResponse:toCorrection:forWord:language:inSpellDocumentWithTag:",
        { (_: AnyObject, _: Int, _: AnyObject?, _: AnyObject?, _: AnyObject?, _: Int) in
            record("correction response")
        } as @convention(block) (AnyObject, Int, AnyObject?, AnyObject?, AnyObject?, Int) -> Void)
    // Find and drag pasteboards are shared with every app, as the clipboard is.
    let selector = NSSelectorFromString("pasteboardWithName:")
    if let method = class_getClassMethod(NSPasteboard.self, selector) {
        typealias Fn = @convention(c) (AnyObject, Selector, NSString) -> NSPasteboard
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        let shared = [NSPasteboard.Name.find.rawValue, NSPasteboard.Name.drag.rawValue, NSPasteboard.Name.font.rawValue, NSPasteboard.Name.ruler.rawValue]
        let block: @convention(block) (AnyObject, NSString) -> NSPasteboard = { cls, name in
            original(cls, selector, shared.contains(name as String) ? "harness.\(name).\(getpid())" as NSString : name)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    } else {
        missing.append("pasteboardWithName:")
    }
    say("text exits blocked, missing=\(missing)")
    let names = [NSPasteboard(name: .find).name.rawValue, NSPasteboard.general.name.rawValue]
    if !names.allSatisfy({ $0.hasPrefix("harness.") }) || !missing.isEmpty {
        say("FATAL text exits not blocked: \(names) missing=\(missing)")
        _exit(94)
    }
}
