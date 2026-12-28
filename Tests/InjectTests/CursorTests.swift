import AppKit
import SwiftUI
import WebKit
import XCDriverCore
import XCTest

@testable import Inject

private let size = NSSize(width: 400, height: 200)
/// Where the pointer comes from, in the plain left half of the window.
private let beside = NSPoint(x: 100, y: 100)
/// The middle of the right half, where the view under test lies.
private let over = NSPoint(x: 300, y: 100)
private let targetFrame = NSRect(x: 200, y: 0, width: 200, height: 200)
/// A window that a popover or a menu brings must be transparent from its creation, so none flashes on the desktop.
@MainActor private let windowsAreTransparent: Void = makeWindowsTransparent()

/// The harness's pointer and cursor on windows of this process, as a hidden copy has them: transparent, click-through
/// and never active. XCTest, not Swift Testing: the pointer's glide runs the run loop from the main thread, which
/// ends the async main of Swift Testing's runner early.
@MainActor
final class CursorTests: XCTestCase {
    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        _ = windowsAreTransparent
        Cursor.interceptRequests()
        VirtualMouse.keepOutRealPointer()
        capturedMenu = nil
        // Each test's pointer comes from nowhere, not from across the next test's window.
        VirtualMouse.location = VirtualMouse.nowhere
    }

    func testThisMacOSHasEveryMethodTheCursorTakes() {
        XCTAssertTrue(Cursor.isAvailable)
    }

    func testNoCursorIsNamedBeforeThePointerHasMoved() {
        XCTAssertNil(Cursor.shapeName)
    }

    func testNamesEachStandardCursorOfACursorRect() throws {
        let names = [
            "arrow", "iBeam", "iBeamVertical", "pointingHand", "openHand", "closedHand", "crosshair", "resizeLeft",
            "resizeRight", "resizeUp", "resizeDown", "disappearingItem",
            "operationNotAllowed", "dragLink", "dragCopy", "contextualMenu", "columnResize", "rowResize", "zoomIn",
            "zoomOut",
        ]
        for name in names {
            try withWindow(RectView(cursor: try XCTUnwrap(standardCursor(name)))) { window in
                try move(to: over, in: window)

                XCTAssertEqual(Cursor.shapeName, name)
            }
        }
    }

    func testDrawsACustomCursorFromItsOwnImageAndHotSpotUnlessAskedForAPictureWithoutOne() throws {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: true) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }

        try withWindow(RectView(cursor: NSCursor(image: image, hotSpot: .zero))) { window in
            try move(to: over, in: window)

            XCTAssertEqual(Cursor.shapeName, "custom")
            for showsCursor in [true, false] {
                let picture = NSBitmapImageRep(cgImage: try XCTUnwrap(Picture.image(showsCursor: showsCursor)))
                // Below and to the right of the hot spot, and nowhere above or to the left of it.
                XCTAssertEqual(isRed(picture, at: NSPoint(x: over.x + 10, y: over.y - 10), of: window), showsCursor)
                XCTAssertFalse(isRed(picture, at: NSPoint(x: over.x - 2, y: over.y + 2), of: window))
            }
        }
    }

    func testShowsWhatATrackingAreaAsksForOnACursorUpdate() throws {
        try expect("crosshair", over: CursorUpdateView())
    }

    func testShowsWhatAViewSetsAsThePointerMoves() throws {
        try expect("pointingHand", over: SetOnMoveView())
    }

    func testShowsAPushedCursorUntilItIsPopped() throws {
        try withWindow(PushView()) { window in
            try move(to: over, in: window)
            XCTAssertEqual(Cursor.shapeName, "dragCopy")

            try move(to: beside, in: window)
            XCTAssertEqual(Cursor.shapeName, "arrow")
        }
    }

    func testShowsATextBeamOverAppKitText() throws {
        let text = NSTextView(frame: targetFrame)
        text.string = String(repeating: "plain text ", count: 80)

        try expect("iBeam", over: text)
        try expect("iBeam", over: NSTextField(string: "field"), filling: false)
    }

    func testShowsAResizeCursorOverASplitViewsDivider() throws {
        let split = NSSplitView(frame: targetFrame)
        split.isVertical = true
        split.dividerStyle = .thick
        let left = NSView(), right = NSView()
        split.addArrangedSubview(left)
        split.addArrangedSubview(right)

        try withWindow(split) { window in
            split.setPosition(100, ofDividerAt: 0)
            settle()

            try move(to: NSPoint(x: targetFrame.minX + left.frame.maxX + split.dividerThickness / 2, y: 100), in: window)

            XCTAssertTrue(["resizeLeftRight", "columnResize"].contains(Cursor.shapeName), Cursor.shapeName ?? "none")
        }
    }

    func testShowsSwiftUIsPointerStyles() throws {
        try expect("pointingHand", over: host(Color.green.pointerStyle(.link)))
        try expect("columnResize", over: host(Color.green.pointerStyle(.columnResize)))
        try expect("openHand", over: host(Color.green.pointerStyle(.grabIdle)))
        try expect("zoomIn", over: host(Color.green.pointerStyle(.zoomIn)))
        try expect("custom", over: host(Color.green.pointerStyle(
            .image(Image(systemName: "star.fill"), hotSpot: .center))))
    }

    func testShowsWhatASwiftUIHoverHandlerAsksForUntilThePointerLeaves() throws {
        var isHeard = false
        let view = host(Color.green.onHover { inside in
            if inside { isHeard = true }
            if inside { NSCursor.crosshair.push() } else { NSCursor.pop() }
        })

        try withWindow(view) { window in
            try move(to: over, in: window)
            XCTAssertTrue(isHeard)
            XCTAssertEqual(Cursor.shapeName, "crosshair")

            try move(to: beside, in: window)
            XCTAssertEqual(Cursor.shapeName, "arrow")
        }
    }

    func testACursorPoppedOverAnotherViewGivesWayToThatViewsOwn() throws {
        var isHeard = false
        let view = host(HStack(spacing: 0) {
            Color.green.onHover { inside in
                if inside { isHeard = true }
                if inside { NSCursor.crosshair.push() } else { NSCursor.pop() }
            }
            CursorRect(cursor: .openHand)
        })

        try withWindow(view) { window in
            try move(to: NSPoint(x: 250, y: 100), in: window)
            XCTAssertTrue(isHeard)
            XCTAssertEqual(Cursor.shapeName, "crosshair")

            try move(to: NSPoint(x: 350, y: 100), in: window)
            XCTAssertEqual(Cursor.shapeName, "openHand")
        }
    }

    func testHearsHoverWhileTheDesktopsCursorIsHidden() throws {
        var isHeard = false

        try withDesktopCursorHidden {
            try withWindow(host(Color.green.onHover { if $0 { isHeard = true } })) { window in
                try move(to: over, in: window)

                XCTAssertTrue(isHeard)
            }
        }
    }

    /// The window server tells a window that opens under the Mac's pointer that the pointer came in, and later that
    /// it left. The test posts those events itself, so it does not depend on where the Mac's pointer is.
    func testAnEnterOrExitEventThatIsNotTheHarnesssOwnReachesNoView() throws {
        var entryCount = 0, exitCount = 0
        let view = host(Color.green.onHover { if $0 { entryCount += 1 } else { exitCount += 1 } })

        // A new window's areas are made from this place, so it is the copy's own before the pointer first moves.
        XCTAssertEqual(NSEvent.mouseLocation, VirtualMouse.nowhere)

        try withWindow(view) { window in
            @MainActor func postAsTheWindowServer(_ type: NSEvent.EventType) throws {
                let area = try XCTUnwrap(view.trackingAreas.first)
                NSApp.postEvent(try XCTUnwrap(NSEvent.enterExitEvent(
                    with: type, location: over, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, trackingNumber: area.hash, userData: nil)), atStart: false)
                Harness.pump(0.3)
            }

            try postAsTheWindowServer(.mouseEntered)
            XCTAssertEqual(entryCount, 0)

            try move(to: over, in: window)
            XCTAssertEqual(entryCount, 1)

            try postAsTheWindowServer(.mouseExited)
            XCTAssertEqual(exitCount, 0)

            try move(to: beside, in: window)
            XCTAssertEqual(exitCount, 1)
        }
    }

    func testHearsNoHoverWhileTheAppItselfHidesItsCursor() throws {
        var entryCount = 0

        try withWindow(host(Color.green.onHover { if $0 { entryCount += 1 } })) { window in
            NSCursor.hide()
            try move(to: over, in: window)
            NSCursor.unhide()
            XCTAssertEqual(entryCount, 0)

            // The pointer's way out crosses the view, which may hear of it then.
            try move(to: beside, in: window)
            let countOutside = entryCount
            // The move that brings the pointer in shows the cursor again, before the view hears of it.
            NSCursor.setHiddenUntilMouseMoves(true)
            try move(to: over, in: window)
            XCTAssertEqual(entryCount, countOutside + 1)
        }
    }

    func testKeepsWhatTheAppSetOverAViewThatMakesItsCursorAnewEachTime() throws {
        try withWindow(NewCursorView()) { window in
            try move(to: over, in: window)
            NSCursor.crosshair.set()

            updateUnderRestingPointer()
            try move(to: NSPoint(x: over.x + 1, y: over.y), in: window)

            XCTAssertEqual(Cursor.shapeName, "crosshair")
        }
    }

    func testACaptureAnswersWithTheDialogThatItsPointerUpdateOpens() throws {
        // At once, and on the run loop's next turn.
        for isDeferred in [false, true] {
            let dialog = makeWindow(size: NSSize(width: 100, height: 60))
            dialog.contentView = RedView()
            dialog.level = .modalPanel
            let opener = DialogOnEnterView(dialog: dialog, isDeferred: isDeferred)

            try withWindow(NSView(frame: targetFrame)) { window in
                try move(to: over, in: window)
                let content = try XCTUnwrap(window.contentView)
                opener.frame = targetFrame
                content.addSubview(opener)
                settle()

                let reply = try captureReply(whileAtMost: 3)

                XCTAssertTrue(reply.wasSentWithDialogOpen, "isDeferred: \(isDeferred)")
                let png = try XCTUnwrap(reply.response?.pngBase64.flatMap { Data(base64Encoded: $0) })
                let picture = try XCTUnwrap(NSBitmapImageRep(data: png))
                XCTAssertTrue(holdsRed(picture), "isDeferred: \(isDeferred)")
            }
            dialog.close()
        }
    }

    func testShowsATextBeamOverASwiftUITextField() throws {
        try expect("iBeam", over: host(TextField("name", text: .constant("typed")).frame(width: 180)))
    }

    func testShowsWhatAWebPageAsksFor() throws {
        for (style, name) in [("pointer", "pointingHand"), ("text", "iBeam"), ("crosshair", "crosshair")] {
            let web = WKWebView(frame: targetFrame)
            web.loadHTMLString("<body style='cursor:\(style);height:200px'></body>", baseURL: nil)
            try withWindow(web) { window in
                // WebKit answers a move from another process, some time after it.
                try move(to: over, in: window)
                for attempt in 0..<50 where Cursor.shapeName != name {
                    settle()
                    try move(to: NSPoint(x: over.x + CGFloat(attempt % 2), y: over.y), in: window)
                }

                XCTAssertEqual(Cursor.shapeName, name)
            }
        }
    }

    func testShowsTheCursorOfAPopoverUnderThePointer() throws {
        try withWindow(NSView(frame: targetFrame)) { window in
            let content = NSViewController()
            content.view = RectView(cursor: .openHand, frame: NSRect(x: 0, y: 0, width: 100, height: 60))
            let popover = NSPopover()
            popover.animates = false
            popover.contentViewController = content
            popover.show(relativeTo: targetFrame, of: try XCTUnwrap(window.contentView), preferredEdge: .maxY)
            defer { popover.close() }
            settle()
            let shown = try XCTUnwrap(content.view.window)
            XCTAssertEqual(shown.alphaValue, 0)

            try VirtualMouse.move(to: shown.convertPoint(toScreen: content.view.convert(NSPoint(x: 50, y: 30), to: nil)))

            XCTAssertEqual(Cursor.shapeName, "openHand")
        }
    }

    func testShowsTheCursorOfASheetUnderThePointer() throws {
        try withWindow(NSView(frame: targetFrame)) { window in
            let sheet = makeWindow(size: NSSize(width: 200, height: 100))
            sheet.contentView = RectView(cursor: .openHand, frame: NSRect(x: 0, y: 0, width: 200, height: 100))
            window.beginSheet(sheet, completionHandler: nil)
            defer { window.endSheet(sheet) }
            settle()

            try VirtualMouse.move(to: NSPoint(x: sheet.frame.midX, y: sheet.frame.midY))

            XCTAssertEqual(Cursor.shapeName, "openHand")
        }
    }

    func testShowsAnArrowWhileAMenuIsOpen() throws {
        try withWindow(RectView(cursor: .iBeam)) { window in
            try move(to: over, in: window)

            capturedMenu = NSMenu()
            defer { capturedMenu = nil }

            XCTAssertEqual(Cursor.shapeName, "arrow")
        }
    }

    func testShowsNoCursorWhileTheAppHidesIt() throws {
        try withWindow(RectView(cursor: .iBeam)) { window in
            try move(to: over, in: window)

            NSCursor.hide()
            XCTAssertEqual(Cursor.shapeName, "hidden")
            NSCursor.unhide()
            XCTAssertEqual(Cursor.shapeName, "iBeam")

            NSCursor.setHiddenUntilMouseMoves(true)
            XCTAssertEqual(Cursor.shapeName, "hidden")
            try move(to: NSPoint(x: over.x + 5, y: over.y), in: window)
            XCTAssertEqual(Cursor.shapeName, "iBeam")
        }
    }

    func testACursorHiddenUntilItChangesStaysHiddenWhenTheSameOneIsAskedFor() throws {
        try withWindow(RectView(cursor: .iBeam)) { window in
            try move(to: over, in: window)

            _ = (NSCursor.self as AnyObject).perform(NSSelectorFromString("hideUntilChanged"))
            NSCursor.iBeam.set()
            XCTAssertEqual(Cursor.shapeName, "hidden")

            NSCursor.crosshair.set()
            XCTAssertEqual(Cursor.shapeName, "crosshair")
        }
    }

    func testShowsWhatASubclassOfNSCursorAsksForInItsOwnSet() throws {
        try withWindow(NSView(frame: targetFrame)) { window in
            try move(to: over, in: window)
            let image = NSImage(size: NSSize(width: 4, height: 4))

            let delegating: NSCursor = TextBeamOnSetCursor(image: image, hotSpot: .zero)
            delegating.set()
            XCTAssertEqual(Cursor.shapeName, "iBeam")

            // One that never reaches NSCursor's `set` asks for nothing.
            let silent: NSCursor = SilentCursor(image: image, hotSpot: .zero)
            silent.set()
            XCTAssertEqual(Cursor.shapeName, "iBeam")
        }
    }

    func testKeepsAParentsCursorWhileThePointerIsOverAChildThatAsksForNone() throws {
        let parent = SetOnEnterView()
        let child = HoverOnlyView(frame: NSRect(x: 50, y: 50, width: 100, height: 100))
        parent.addSubview(child)

        try withWindow(parent) { window in
            let parentAlone = NSPoint(x: 220, y: 20)
            for point in [parentAlone, over, parentAlone] {
                try move(to: point, in: window)
                XCTAssertEqual(Cursor.shapeName, "crosshair")
            }

            try move(to: beside, in: window)
            XCTAssertEqual(Cursor.shapeName, "arrow")
        }
    }

    func testAChildsPoppedCursorGivesBackTheParents() throws {
        let parent = SetOnEnterView()
        parent.addSubview(PushView(frame: NSRect(x: 50, y: 50, width: 100, height: 100)))

        try withWindow(parent) { window in
            let parentAlone = NSPoint(x: 220, y: 20)
            for (point, name) in [(parentAlone, "crosshair"), (over, "dragCopy"), (parentAlone, "crosshair")] {
                try move(to: point, in: window)
                XCTAssertEqual(Cursor.shapeName, name)
            }
        }
    }

    func testAResizableWindowsEdgeCursorGoesWithTheEdge() throws {
        try withWindow(RectView(cursor: .openHand)) { window in
            let front = makeWindow(size: size)
            front.styleMask.insert(.resizable)
            front.level = .floating
            front.orderFrontRegardless()
            defer { front.close() }
            settle()
            let edge = NSPoint(x: size.width - 1, y: 100)

            try move(to: edge, in: front)
            XCTAssertNotEqual(Cursor.shapeName, "arrow")
            try move(to: beside, in: front)
            XCTAssertEqual(Cursor.shapeName, "arrow")

            try move(to: edge, in: front)
            front.close()
            updateUnderRestingPointer()
            XCTAssertEqual(Cursor.shapeName, "openHand")
        }
    }

    func testFollowsContentThatChangesUnderARestingPointer() throws {
        try withWindow(RectView(cursor: .openHand)) { window in
            try move(to: over, in: window)
            let content = try XCTUnwrap(window.contentView)

            content.subviews.forEach { $0.removeFromSuperview() }
            updateUnderRestingPointer()
            XCTAssertEqual(Cursor.shapeName, "arrow")

            let entered = SetOnEnterView(frame: targetFrame)
            content.addSubview(entered)
            updateUnderRestingPointer()
            XCTAssertEqual(Cursor.shapeName, "crosshair")

            entered.removeFromSuperview()
            updateUnderRestingPointer()
            XCTAssertEqual(Cursor.shapeName, "arrow")
        }
    }

    func testFollowsAWindowThatClosesUnderARestingPointer() throws {
        try withWindow(RectView(cursor: .openHand)) { window in
            let front = makeWindow(size: size)
            front.contentView = RectView(cursor: .iBeam)
            front.level = .floating
            front.orderFrontRegardless()
            settle()
            try move(to: over, in: front)
            XCTAssertEqual(Cursor.shapeName, "iBeam")

            front.close()
            updateUnderRestingPointer()

            XCTAssertEqual(Cursor.shapeName, "openHand")
        }
    }

    func testFollowsASwiftUIPointerStyleUncoveredUnderARestingPointer() throws {
        try withWindow(host(Color.green.pointerStyle(.link))) { window in
            let front = makeWindow(size: size)
            front.level = .floating
            front.orderFrontRegardless()
            settle()
            try move(to: over, in: front)
            XCTAssertEqual(Cursor.shapeName, "arrow")

            front.close()
            updateUnderRestingPointer()

            XCTAssertEqual(Cursor.shapeName, "pointingHand")
        }
    }

    func testFollowsSwiftUIContentThatScrollsUnderARestingPointer() throws {
        let blocks = ScrollView {
            VStack(spacing: 0) {
                Color.green.frame(height: 300).pointerStyle(.link)
                Color.blue.frame(height: 300).pointerStyle(.zoomIn)
                Color.gray.frame(height: 300)
            }
        }

        try withWindow(host(blocks)) { window in
            try move(to: over, in: window)
            XCTAssertEqual(Cursor.shapeName, "pointingHand")

            for name in ["zoomIn", "arrow"] {
                try scroll(byY: -300, at: over, in: window)
                updateUnderRestingPointer()

                XCTAssertEqual(Cursor.shapeName, name)
            }
        }
    }

    func testAResizedWindowLeavesNoStaleCursor() throws {
        let target = RectView(cursor: .openHand)

        try withWindow(target) { window in
            try move(to: over, in: window)

            target.frame = NSRect(x: 350, y: 0, width: 50, height: 200)
            updateUnderRestingPointer()

            XCTAssertEqual(Cursor.shapeName, "arrow")
        }
    }

    func testNamesNoCursorWithThePointerOutsideEveryWindow() throws {
        try withWindow(RectView(cursor: .iBeam)) { window in
            try move(to: NSPoint(x: size.width + 50, y: 100), in: window)

            XCTAssertNil(Cursor.shapeName)
        }
    }

    func testNamesNoCursorWhoseImageIsTooLargeToDraw() throws {
        let huge = NSCursor(image: NSImage(size: NSSize(width: 100_000, height: 100_000)), hotSpot: .zero)

        try withWindow(NSView(frame: targetFrame)) { window in
            try move(to: over, in: window)
            huge.set()

            XCTAssertNil(Cursor.shapeName)
        }
    }

    func testTakesRequestsMadeOffTheMainThread() throws {
        try withWindow(NSView(frame: targetFrame)) { window in
            try move(to: over, in: window)
            let asked = expectation(description: "asked")

            DispatchQueue.global().async {
                NSCursor.crosshair.push()
                NSCursor.iBeam.set()
                _ = NSCursor.current
                NSCursor.hide()
                NSCursor.unhide()
                asked.fulfill()
            }
            wait(for: [asked], timeout: 5)
            settle()

            XCTAssertEqual(Cursor.shapeName, "iBeam")
            XCTAssertEqual(NSCursor.current, .iBeam)
            NSCursor.pop()
        }
    }

    func testTakesAMethodWithOtherTypesForAMissingOne() {
        XCTAssertTrue(Cursor.hasMethod(NSWindow.self, "_shouldShowCursorRects", types: "B@:"))
        XCTAssertFalse(Cursor.hasMethod(NSWindow.self, "_shouldShowCursorRects", types: "v@:"))
        XCTAssertFalse(Cursor.hasMethod(NSWindow.self, "_noSuchMethod", types: "B@:"))
    }

    // MARK: the desktop

    /// Stands in for the window server's answer that the Mac's cursor is hidden, with the harness's replacement laid
    /// over it as at a copy's start. The real cursor is not touched.
    private func withDesktopCursorHidden(_ body: () throws -> Void) throws {
        let method = try XCTUnwrap(class_getClassMethod(NSCursor.self, NSSelectorFromString("_isHidden")))
        let harness = method_getImplementation(method)
        let hidden: @convention(block) (AnyObject) -> Bool = { _ in true }
        method_setImplementation(method, imp_implementationWithBlock(hidden))
        defer { method_setImplementation(method, harness) }
        Cursor.interceptHiddenQuery()
        try body()
    }

    // MARK: capture

    /// The reply to a capture request, and whether it came while a dialog's loop still ran. A dialog is ended after
    /// `seconds` either way, so that a capture held behind it fails the test and does not hang it.
    private func captureReply(
        whileAtMost seconds: TimeInterval
    ) throws -> (response: DriverResponse?, wasSentWithDialogOpen: Bool) {
        let pipe = Pipe()
        let standardReply = replyFD
        replyFD = pipe.fileHandleForWriting.fileDescriptor
        defer { replyFD = standardReply }
        var line = Data()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            DispatchQueue.main.async { line.append(data) }
        }
        defer { pipe.fileHandleForReading.readabilityHandler = nil }
        var isAnswered = false, wasSentWithDialogOpen = false
        let end = Timer(timeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated {
                if NSApp.modalWindow != nil { NSApp.abortModal() }
            }
        }
        RunLoop.main.add(end, forMode: .common)
        defer { end.invalidate() }
        let request = LiveRequest(id: "1", command: .macui(arguments: [
            "capture", "--pid", "2", "--bundle-id", "test", "--app-path", "/tmp/Test.app", "--output", "/tmp/screen.png",
        ]))

        Commands.run(String(decoding: try DriverJSON.encode(request), as: UTF8.self)) {
            isAnswered = true
            wasSentWithDialogOpen = NSApp.modalWindow != nil
            if wasSentWithDialogOpen { NSApp.abortModal() }
        }
        let deadline = Date(timeIntervalSinceNow: seconds + 1)
        while (!isAnswered || line.last != 10) && Date() < deadline { settle() }

        return (try? DriverJSON.decodeResponse(from: line), wasSentWithDialogOpen)
    }

    private func holdsRed(_ picture: NSBitmapImageRep) -> Bool {
        (0..<picture.pixelsWide).contains { x in
            (0..<picture.pixelsHigh).contains { y in
                let color = picture.colorAt(x: x, y: y)
                return (color?.redComponent ?? 0) > 0.8 && (color?.greenComponent ?? 1) < 0.4
            }
        }
    }

    // MARK: windows and pointer

    private func makeWindow(size: NSSize) -> NSWindow {
        let window = KeyWindow(
            contentRect: NSRect(origin: NSPoint(x: 200, y: 200), size: size), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        return window
    }

    /// A shown window with `target` in its right half, its pointer at `beside`.
    private func withWindow(
        _ target: NSView, filling: Bool = true, _ body: (NSWindow) throws -> Void
    ) throws {
        let window = makeWindow(size: size)
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        target.frame = filling ? targetFrame : NSRect(x: 220, y: 88, width: 160, height: 24)
        content.addSubview(target)
        window.contentView = content
        window.orderFrontRegardless()
        defer { window.close() }
        settle()
        try move(to: beside, in: window)
        try body(window)
    }

    private func expect(
        _ name: String, over target: NSView, filling: Bool = true, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        try withWindow(target, filling: filling) { window in
            try move(to: over, in: window)

            XCTAssertEqual(Cursor.shapeName, name, file: file, line: line)
        }
    }

    private func move(to point: NSPoint, in window: NSWindow) throws {
        try VirtualMouse.move(to: window.convertPoint(toScreen: point))
    }

    private func scroll(byY deltaY: Double, at point: NSPoint, in window: NSWindow) throws {
        let event = try VirtualMouse.scrollEvent(deltaX: 0, deltaY: deltaY, window.convertPoint(toScreen: point), window)
        try XCTUnwrap(window.contentView?.hitTest(point)).scrollWheel(with: event)
        settle()
    }

    /// As a capture does: the run loop's next turns are for what SwiftUI then asks.
    private func updateUnderRestingPointer() {
        VirtualMouse.updateUnderRestingPointer()
        Harness.pump(0.1)
    }

    /// Time for layout, and for the run loop to do what the views asked of it.
    private func settle() {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
    }

    private func host(_ view: some View) -> NSView {
        NSHostingView(rootView: view.frame(maxWidth: .infinity, maxHeight: .infinity))
    }

    // MARK: looking

    private func standardCursor(_ name: String) -> NSCursor? {
        let selector = name == "iBeamVertical" ? "IBeamCursorForVerticalLayout" : "\(name == "iBeam" ? "IBeam" : name)Cursor"
        return (NSCursor.self as AnyObject).perform(NSSelectorFromString(selector))?.takeUnretainedValue() as? NSCursor
    }

    /// `point` is in the window, from its bottom left corner; the picture has pixels and counts from the top.
    private func isRed(_ picture: NSBitmapImageRep, at point: NSPoint, of window: NSWindow) -> Bool {
        let scale = CGFloat(picture.pixelsWide) / window.frame.width
        let color = picture.colorAt(x: Int(point.x * scale), y: picture.pixelsHigh - Int(point.y * scale))
        return (color?.redComponent ?? 0) > 0.8 && (color?.greenComponent ?? 1) < 0.4
    }
}

/// A copy's window is key inside its own process, where SwiftUI and text views look for that. Under the test runner
/// `makeKey` makes no window key.
private final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

private final class RectView: NSView {
    private let cursor: NSCursor

    init(cursor: NSCursor, frame: NSRect = .zero) {
        self.cursor = cursor
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { nil }
    override func resetCursorRects() { addCursorRect(bounds, cursor: cursor) }
}

private class TrackingView: NSView {
    var options: NSTrackingArea.Options { [] }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: options.union([.inVisibleRect, .activeAlways]), owner: self))
    }
}

private final class CursorUpdateView: TrackingView {
    override var options: NSTrackingArea.Options { [.cursorUpdate] }
    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }
}

private final class SetOnMoveView: TrackingView {
    override var options: NSTrackingArea.Options { [.mouseMoved] }
    override func mouseMoved(with event: NSEvent) { NSCursor.pointingHand.set() }
}

private final class PushView: TrackingView {
    override var options: NSTrackingArea.Options { [.mouseEnteredAndExited] }
    override func mouseEntered(with event: NSEvent) { NSCursor.dragCopy.push() }
    override func mouseExited(with event: NSEvent) { NSCursor.pop() }
}

private final class SetOnEnterView: TrackingView {
    override var options: NSTrackingArea.Options { [.mouseEnteredAndExited] }
    override func mouseEntered(with event: NSEvent) { NSCursor.crosshair.set() }
}

private final class HoverOnlyView: TrackingView {
    override var options: NSTrackingArea.Options { [.mouseEnteredAndExited] }
    override func mouseEntered(with event: NSEvent) {}
    override func mouseExited(with event: NSEvent) {}
}

private final class TextBeamOnSetCursor: NSCursor {
    override func set() { NSCursor.iBeam.set() }
}

private final class SilentCursor: NSCursor {
    override func set() {}
}

private struct CursorRect: NSViewRepresentable {
    let cursor: NSCursor
    func makeNSView(context: Context) -> RectView { RectView(cursor: cursor) }
    func updateNSView(_ view: RectView, context: Context) {}
}

private final class NewCursorView: NSView {
    override func resetCursorRects() {
        let image = NSImage(size: NSSize(width: 8, height: 8), flipped: true) { rect in
            NSColor.blue.setFill()
            rect.fill()
            return true
        }
        addCursorRect(bounds, cursor: NSCursor(image: image, hotSpot: .zero))
    }
}

private final class RedView: NSView {
    override func draw(_ rect: NSRect) {
        NSColor.red.setFill()
        bounds.fill()
    }
}

private final class DialogOnEnterView: TrackingView {
    private let dialog: NSWindow
    private let isDeferred: Bool

    init(dialog: NSWindow, isDeferred: Bool) {
        self.dialog = dialog
        self.isDeferred = isDeferred
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }
    override var options: NSTrackingArea.Options { [.mouseEnteredAndExited] }

    override func mouseEntered(with event: NSEvent) {
        let open = { [dialog] in _ = NSApp.runModal(for: dialog) }
        if isDeferred { DispatchQueue.main.async { MainActor.assumeIsolated { open() } } } else { open() }
    }
}
