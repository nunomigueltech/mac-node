import AppKit
import ObjectiveC
import UICore
import XCDriverCore

// Apple's own audit engine, the private AccessibilityAudit.framework, set up to audit the process it runs in. Every
// class, method and constant it needs is looked up before an audit; one that macOS no longer has ends the audit with
// its name.

private let framework = "/System/Library/PrivateFrameworks/AccessibilityAudit.framework/Versions/A/AccessibilityAudit"

func makeAuditError(_ reason: String) -> MacUIError {
    .internalFailure("The accessibility audit cannot run in this copy: \(reason)")
}

/// The engine's screen capture asks the window server, which sees nothing of a transparent window and may raise a
/// privacy prompt. It is answered from the copy's own drawing instead, taken before the audit starts.
enum AuditCapture {
    nonisolated(unsafe) static var picture: CGImage?
    /// The picture's frame in AppKit's screen coordinates: run inside the app, the engine names rects in them.
    nonisolated(unsafe) static var frame = CGRect.zero
    /// The captures of this audit that should have had a picture and got none.
    nonisolated(unsafe) static var unanswered: [String] = []
    /// The captures of this audit that the engine gets no picture for, as there is nothing or too little to judge.
    nonisolated(unsafe) static var skipped: [(rect: CGRect, reason: String)] = []
    nonisolated(unsafe) static var answered = 0

    static func start(with picture: CGImage, frame: CGRect) {
        (self.picture, self.frame, unanswered, skipped, answered) = (picture, frame, [], [], 0)
    }

    fileprivate static func answer(for rect: CGRect, dataKey: String, scaleKey: String) -> NSDictionary? {
        guard let picture, frame.width > 0, frame.height > 0 else {
            unanswered.append("\(rect): there is no picture")
            return nil
        }
        let scale = CGFloat(picture.width) / frame.width
        // Nothing to read there, as of text scrolled out of view: the engine gets no picture and judges no contrast.
        guard frame.intersects(rect) else {
            skipped.append((rect, "it lies outside the app's windows"))
            return nil
        }
        let pixels = CGRect(x: rect.minX - frame.minX, y: frame.maxY - rect.maxY, width: rect.width, height: rect.height)
            .applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        let cannotBeCutOut = "\(rect): it cannot be cut out of the picture"
        guard let part = picture.cropping(to: pixels) else {
            unanswered.append(cannotBeCutOut)
            return nil
        }
        // Of text that barely reaches into a window, only the rows inside the picture are cut out.
        guard ContrastCheck.canJudge(pictureHeight: part.height) else {
            skipped.append((rect, "its picture is less than \(ContrastCheck.minimumPictureHeight) pixels high"))
            return nil
        }
        guard let png = NSBitmapImageRep(cgImage: part).representation(using: .png, properties: [:]) else {
            unanswered.append(cannotBeCutOut)
            return nil
        }
        answered += 1
        return [dataKey: png, scaleKey: Double(scale)]
    }
}

struct AuditEngine {
    private let auditerClass: NSObject.Type
    private let support: AnyObject

    /// Set up once: the replaced methods stay for as long as the copy lives.
    nonisolated(unsafe) private static var loaded: Result<AuditEngine, Error>?
    /// The application element that the engine is told to audit, and whether it has asked for it.
    nonisolated(unsafe) private static var application: AnyObject?
    nonisolated(unsafe) static var hasAskedForTarget = false

    @MainActor
    static func load() throws -> AuditEngine {
        let result = loaded ?? Result { try AuditEngine() }
        loaded = result
        return try result.get()
    }

    @MainActor
    private init() throws {
        guard dlopen(framework, RTLD_NOW) != nil else {
            throw makeAuditError("AccessibilityAudit.framework did not load: \(String(cString: dlerror()))")
        }
        try Self.replaceScreenCapture()
        try Self.replaceObserverRegistration()
        let managers: AnyClass = try Self.find("AXAuditPluginManager")
        try Self.require(managers, "sharedManager")
        guard let manager = (managers as AnyObject).perform(NSSelectorFromString("sharedManager"))?.takeUnretainedValue()
        else { throw makeAuditError("AXAuditPluginManager has no shared manager") }
        try Self.require(manager, "loadAuditBundles")
        _ = manager.perform(NSSelectorFromString("loadAuditBundles"))
        blockWhatWasLoadedSinceTheStart()
        try Self.replaceTargetApplication()
        guard let auditerClass = try Self.find("AXAuditer") as? NSObject.Type else {
            throw makeAuditError("AXAuditer is not an object class")
        }
        for selector in ["setDelegate:", "setTargetPid:", "allSupportedAuditTypes", "startWithAuditTypes:"]
        where !auditerClass.instancesRespond(to: NSSelectorFromString(selector)) {
            throw makeAuditError("AXAuditer has no method \(selector)")
        }
        self.auditerClass = auditerClass
        support = try Self.find("AXAuditAutomationSupport")
        for selector in ["shortDescriptionForAuditIssue:", "longDescriptionForAuditIssue:"] {
            try Self.require(support, selector)
        }
    }

    /// Starts an audit of this process for the types of `names`; `delegate` hears what is found and when it is done.
    /// The caller keeps both the returned object and the delegate until then.
    func start(types names: [String], delegate: NSObject) throws -> NSObject {
        let auditer = auditerClass.init()
        auditer.setValue(delegate, forKey: "delegate")
        auditer.setValue(getpid(), forKey: "targetPid")
        let supported = auditer.perform(NSSelectorFromString("allSupportedAuditTypes"))?.takeUnretainedValue()
        let types = (supported as? NSSet)?.allObjects ?? supported as? [Any] ?? []
        let chosen = types.filter { names.contains("\($0)") }
        let missing = names.filter { name in !chosen.contains { "\($0)" == name } }
        guard missing.isEmpty, !chosen.isEmpty else {
            throw makeAuditError("this macOS has no audit of the types \(missing.isEmpty ? names : missing)")
        }
        let selection: Any = supported is NSSet ? NSSet(array: chosen) : chosen as NSArray
        auditer.perform(NSSelectorFromString("startWithAuditTypes:"), with: selection)
        return auditer
    }

    /// The engine's text for an issue; `name` is one of the two methods that `init` has found.
    func describe(_ issue: NSObject, with name: String) -> String {
        let text = support.perform(NSSelectorFromString(name), with: issue)?.takeUnretainedValue() as? String
        return (text ?? "").replacingOccurrences(of: "\n", with: " ")
    }

    private static func find(_ name: String) throws -> AnyClass {
        guard let cls = NSClassFromString(name) else { throw makeAuditError("there is no class \(name)") }
        return cls
    }

    private static func require(_ object: AnyObject, _ selector: String) throws {
        guard object.responds(to: NSSelectorFromString(selector)) else {
            throw makeAuditError("\(object) has no method \(selector)")
        }
    }

    private static func replaceMethod(_ name: String, of cls: AnyClass, _ block: Any) throws {
        guard let method = class_getInstanceMethod(cls, NSSelectorFromString(name)) else {
            throw makeAuditError("\(NSStringFromClass(cls)) has no method \(name)")
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func readConstant(_ name: String) throws -> String {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else {
            throw makeAuditError("there is no constant \(name)")
        }
        return symbol.load(as: NSString.self) as String
    }

    private static func replaceScreenCapture() throws {
        let manager: AnyClass = try find("AXFScreenCaptureManager")
        let dataKey = try readConstant("AXFScreenCaptureImageDataKey")
        let scaleKey = try readConstant("AXFScreenCaptureDisplayNativeScaleKey")
        let capture: @convention(block) (AnyObject, CGRect) -> AnyObject? = { _, rect in
            AuditCapture.answer(for: rect, dataKey: dataKey, scaleKey: scaleKey)
        }
        try replaceMethod("captureScreenshotForFrame:", of: manager, capture)
        // Its other ways to a picture have not been seen to be called; they must still never reach the window server.
        let refuse: @convention(block) (AnyObject, CGRect) -> AnyObject? = { _, rect in
            AuditCapture.unanswered.append("\(rect): asked for in a way the harness does not answer")
            return nil
        }
        for name in methodNames(of: manager) where isOtherCapture(name) {
            try replaceMethod(name, of: manager, refuse)
        }
        // And one that a new macOS adds under a name of its own would not be among them.
        for name in ["_drawCaptureImageForRect:", "screenShotImageForRect:"] where !methodNames(of: manager).contains(name) {
            throw makeAuditError("\(NSStringFromClass(manager)) has no method \(name)")
        }
    }

    private static func isOtherCapture(_ name: String) -> Bool {
        let lowercased = name.lowercased()
        return name != "captureScreenshotForFrame:" && (lowercased.contains("capture") || lowercased.contains("screenshot"))
    }

    private static func methodNames(of cls: AnyClass) -> [String] {
        var count: UInt32 = 0
        guard let list = class_copyMethodList(cls, &count) else { return [] }
        defer { free(list) }
        return (0..<Int(count)).map { NSStringFromSelector(method_getName(list[$0])) }
    }

    /// The engine observes the app it audits for changes, which one audit does not need, and macOS crashes a copy that
    /// does: HIServices writes an observer's list of notifications on one thread while the thread that hears of a
    /// view of another process joining the app reads it, without a lock. So the framework gets no observer at all.
    @MainActor
    private static func replaceObserverRegistration() throws {
        let manager: AnyClass = try find("AXFObserverManagerIPC")
        let register = "addObserver:selector:name:element:application:queue:"
        // A block that takes other arguments than the method's would crash the copy.
        guard Cursor.hasMethod(manager, register, types: "B@:@:@@@@") else {
            throw makeAuditError("\(NSStringFromClass(manager)) has no method \(register) with the expected types")
        }
        typealias Register = @convention(block) (
            AnyObject, AnyObject?, Selector?, AnyObject?, AnyObject?, AnyObject?, AnyObject?
        ) -> ObjCBool
        let skip: Register = { _, _, _, _, _, _, _ in true }
        try replaceMethod(register, of: manager, skip)
    }

    /// The engine finds its target among the applications that LaunchServices lists, where a hidden copy is not.
    /// This hands it the copy's own application element instead.
    @MainActor
    private static func replaceTargetApplication() throws {
        let element: AnyClass = try find("AXFUIElement")
        let make = NSSelectorFromString("createApplication:")
        typealias Make = @convention(c) (AnyObject, Selector, Int32) -> AnyObject?
        guard let method = class_getClassMethod(element, make),
            let own = unsafeBitCast(method_getImplementation(method), to: Make.self)(element, make, getpid())
        else { throw makeAuditError("AXFUIElement cannot make an application element") }
        application = own
        let block: @convention(block) (AnyObject) -> AnyObject? = { _ in
            hasAskedForTarget = true
            return application
        }
        try replaceMethod("targetApplication", of: find("AXAuditCategoryGeneral"), block)
    }
}
