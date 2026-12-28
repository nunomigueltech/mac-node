import AppKit
import Testing

@testable import Inject

@MainActor
@Test func onlyTheVirtualMousesPointerEventsReachTheApp() throws {
    let app = NSApplication.shared
    RealMouse.block()
    var heard: [Int] = []
    let monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .mouseEntered, .mouseExited, .cursorUpdate]) {
        heard.append($0.eventNumber)
        return $0
    }
    defer { monitor.map(NSEvent.removeMonitor) }

    let real = try makePointerEvents(numbered: 1)
    let virtual = try makePointerEvents(numbered: 2)
    virtual.forEach(RealMouse.markAsVirtual)
    (real + virtual).forEach(app.sendEvent)

    #expect(heard == [2, 2, 2, 2])
}

/// The window server tells a window that opens under the Mac's pointer that the pointer came in. AppKit hands such an
/// event to the tracking area without sending it to the app, so the test posts one and reads what the owner heard.
@MainActor
@Test func anEnterEventThatIsNotTheHarnesssOwnReachesNoTrackingArea() throws {
    let app = NSApplication.shared
    RealMouse.block()
    let owner = EnterCounter()
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: owner)
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: .borderless, backing: .buffered,
        defer: false)
    window.isReleasedWhenClosed = false
    window.contentView?.addTrackingArea(area)

    app.postEvent(try #require(NSEvent.enterExitEvent(
        with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: area.hash, userData: nil)),
        atStart: false)
    let until = Date(timeIntervalSinceNow: 0.3)
    while let event = app.nextEvent(matching: .any, until: until, inMode: .default, dequeue: true) {
        app.sendEvent(event)
    }

    #expect(owner.enterCount == 0)
}

private final class EnterCounter: NSResponder {
    var enterCount = 0
    override func mouseEntered(with event: NSEvent) { enterCount += 1 }
}

@MainActor
private func makePointerEvents(numbered number: Int) throws -> [NSEvent] {
    let moved = NSEvent.mouseEvent(
        with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
        eventNumber: number, clickCount: 0, pressure: 0)
    let others = [NSEvent.EventType.mouseEntered, .mouseExited, .cursorUpdate].map { type in
        NSEvent.enterExitEvent(
            with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: number, trackingNumber: 0, userData: nil)
    }
    return try ([moved] + others).map { try #require($0) }
}
