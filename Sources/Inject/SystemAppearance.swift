import AppKit
import ObjectiveC
import UICore
import XCDriverCore

// The look the copy sees as the system's, whatever the Mac is set to. The app's own choice still wins, and AppKit's
// panels follow, as after a change in System Settings. The Mac has no public way to do this for one process, so this
// calls a private method that AppKit keeps for its own tests, and looks it up first: another macOS may drop it.

func setSystemAppearance(_ mode: AppearanceMode) throws {
    let selector = NSSelectorFromString("_setSystemAppearanceTestingOverride:")
    guard let method = class_getClassMethod(NSAppearance.self, selector) else {
        throw MacUIError.invalidInput("This macOS cannot set the look of a live app: NSAppearance has no \(selector)")
    }
    typealias Fn = @convention(c) (AnyClass, Selector, Int) -> Void
    let setOverride = unsafeBitCast(method_getImplementation(method), to: Fn.self)
    // The method takes a number: 1 is light and 2 is dark.
    setOverride(NSAppearance.self, selector, mode == .dark ? 2 : 1)
}
