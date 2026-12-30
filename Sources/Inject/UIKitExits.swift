import AppKit
import ObjectiveC

/// Screens of UIKit's that another process fills, on the real desktop or from the writer's own data.
private let outsideScreens = [
    "UIActivityViewController", "UIDocumentPickerViewController", "UIDocumentBrowserViewController",
    "UIReferenceLibraryViewController", "UIImagePickerController", "PHPickerViewController",
    "SFSafariViewController", "MFMailComposeViewController", "QLPreviewController",
]

/// The first of `controller` and its child controllers that is one of `outsideScreens`, by name. Asked at the time:
/// a framework that loads later is found too.
@MainActor
private func findOutsideScreen(in controller: NSObject) -> String? {
    if let name = outsideScreens.first(where: { Call.isKind(controller, $0) }) { return name }
    let children = Call.value("childViewControllers", controller) as? [NSObject] ?? []
    return children.lazy.compactMap(findOutsideScreen).first
}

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
        unreportedFailures.append("The app tried \(what), which a light iPhone copy does not allow")
    }

    typealias Opened = @convention(block) (Bool) -> Void
    // A scene opens links without asking the application.
    for className in ["UIApplication", "UIScene"] {
        put(className, "openURL:options:completionHandler:", { (_: AnyObject, _: AnyObject?, _: AnyObject?, done: Opened?) in
            refuse("to open a link")
            DispatchQueue.main.async { done?(false) }
        } as @convention(block) (AnyObject, AnyObject?, AnyObject?, Opened?) -> Void)
    }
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
            if let outside = MainActor.assumeIsolated({ findOutsideScreen(in: shown) }) {
                return MainActor.assumeIsolated { refuse("to show the screen \(outside)") }
            }
            original(parent, NSSelectorFromString(present), shown, animated, done)
        } as @convention(block) (AnyObject, NSObject, Bool, AnyObject?) -> Void)
    } else {
        unblocked.append("UIViewController.\(present)")
    }

    // SwiftUI puts a screen that the app wraps inside one of its own, a sheet's among them, as a child.
    let addChild = "addChildViewController:"
    if let controller: AnyClass = NSClassFromString("UIViewController"),
        let method = class_getInstanceMethod(controller, NSSelectorFromString(addChild))
    {
        typealias AddChild = @convention(c) (AnyObject, Selector, NSObject) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: AddChild.self)
        put("UIViewController", addChild, { (parent: AnyObject, child: NSObject) in
            if let outside = MainActor.assumeIsolated({ findOutsideScreen(in: child) }) {
                return MainActor.assumeIsolated { refuse("to show the screen \(outside)") }
            }
            original(parent, NSSelectorFromString(addChild), child)
        } as @convention(block) (AnyObject, NSObject) -> Void)
    } else {
        unblocked.append("UIViewController.\(addChild)")
    }

    // The arguments of these differ, so each block takes only the receiver.
    for name in [
        "presentPreviewAnimated:", "presentOptionsMenuFromRect:inView:animated:",
        "presentOptionsMenuFromBarButtonItem:animated:", "presentOpenInMenuFromRect:inView:animated:",
        "presentOpenInMenuFromBarButtonItem:animated:",
    ] {
        put("UIDocumentInteractionController", name, { (_: AnyObject) -> Bool in refuse("to show a document"); return false }
            as @convention(block) (AnyObject) -> Bool)
    }
    // Loaded here when the app has not: a class that came later would not be blocked.
    dlopen("/System/Library/Frameworks/AuthenticationServices.framework/AuthenticationServices", RTLD_NOW)
    put("ASWebAuthenticationSession", "start", { (_: AnyObject) -> Bool in refuse("to sign in on the web"); return false }
        as @convention(block) (AnyObject) -> Bool)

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
