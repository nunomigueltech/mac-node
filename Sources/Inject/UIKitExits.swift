import AppKit
import ObjectiveC

/// Screens of UIKit's that another process fills, on the real desktop or from the writer's own data.
private let outsideScreens = [
    "UIActivityViewController", "UIDocumentPickerViewController", "UIDocumentBrowserViewController",
    "UIReferenceLibraryViewController", "UIImagePickerController", "PHPickerViewController",
]

/// The ways out of a Mac Catalyst app that are UIKit's own. AppKit's blocks cover the rest.
@MainActor
func blockUIKitExits() {
    var unblocked: [String] = []
    func put(_ className: String, _ name: String, _ block: Any, onClass: Bool = false) {
        guard let cls: AnyClass = NSClassFromString(className), let target = onClass ? object_getClass(cls) : cls,
            replaceAndProve(target, name, block)
        else { return unblocked.append("\(className).\(name)") }
    }
    func refuse(_ what: String) {
        say("BLOCKED \(what)")
        unreportedFailures.append("The app asked for \(what), which a light iPhone copy cannot show")
    }

    typealias Opened = @convention(block) (Bool) -> Void
    put("UIApplication", "openURL:options:completionHandler:", { (_: AnyObject, _: AnyObject?, _: AnyObject?, done: Opened?) in
        refuse("to open a link")
        DispatchQueue.main.async { done?(false) }
    } as @convention(block) (AnyObject, AnyObject?, AnyObject?, Opened?) -> Void)
    put("UIApplication", "openURL:", { (_: AnyObject, _: AnyObject?) -> Bool in
        refuse("to open a link")
        return false
    } as @convention(block) (AnyObject, AnyObject?) -> Bool)

    let present = "presentViewController:animated:completion:"
    if let controller: AnyClass = NSClassFromString("UIViewController"),
        let method = class_getInstanceMethod(controller, NSSelectorFromString(present))
    {
        typealias Present = @convention(c) (AnyObject, Selector, NSObject, Bool, AnyObject?) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Present.self)
        put("UIViewController", present, { (parent: AnyObject, shown: NSObject, animated: Bool, done: AnyObject?) in
            let outside = outsideScreens.first { name in
                NSClassFromString(name).map { shown.isKind(of: $0) } ?? false
            }
            if let outside { return MainActor.assumeIsolated { refuse("the screen \(outside)") } }
            original(parent, NSSelectorFromString(present), shown, animated, done)
        } as @convention(block) (AnyObject, NSObject, Bool, AnyObject?) -> Void)
    } else {
        unblocked.append("UIViewController.\(present)")
    }

    for name in [
        "presentAnimated:completionHandler:", "presentFromRect:inView:animated:completionHandler:",
        "presentFromBarButtonItem:animated:completionHandler:", "printToPrinter:completionHandler:",
    ] {
        // The arguments differ, so the block takes only the receiver.
        put("UIPrintInteractionController", name, { (_: AnyObject) -> Bool in refuse("to print"); return false }
            as @convention(block) (AnyObject) -> Bool)
    }
    // Never teach the writer's dictionary.
    for name in ["learnWord:", "unlearnWord:"] {
        put("UITextChecker", name, { (_: AnyObject, _: AnyObject?) in say("BLOCKED UITextChecker \(name)") }
            as @convention(block) (AnyObject, AnyObject?) -> Void, onClass: true)
    }
    say("UIKit exits blocked, unblocked=\(unblocked)")
    if !unblocked.isEmpty { say("FATAL UIKit ways out not blocked: \(unblocked)"); _exit(94) }
}
