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
