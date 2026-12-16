import CoreGraphics
import Foundation
import UICore

/// Synthetic input. Mouse and wheel events go to the screen point (the caller has run the point guard);
/// keyboard events go straight to the target's pid.
enum EventPosting {
    private static let maxUTF16UnitsPerEvent = 20
    private static let clickHoldSeconds = 0.03
    private static let linesPerScrollAmount = 5

    static func click(at point: Point) throws {
        let location = CGPoint(x: point.x, y: point.y)
        try post(mouseEvent: .leftMouseDown, at: location)
        Thread.sleep(forTimeInterval: clickHoldSeconds)
        try post(mouseEvent: .leftMouseUp, at: location)
    }

    static func scroll(_ direction: ScrollDirection, amount: Int, at point: Point) throws {
        let lines = Int32(amount * linesPerScrollAmount)
        let (vertical, horizontal): (Int32, Int32) =
            switch direction {
            case .up: (lines, 0)
            case .down: (-lines, 0)
            case .left: (0, lines)
            case .right: (0, -lines)
            }
        let location = CGPoint(x: point.x, y: point.y)
        try post(mouseEvent: .mouseMoved, at: location)
        guard
            let event = CGEvent(
                scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: vertical, wheel2: horizontal,
                wheel3: 0)
        else { throw MacUIError.internalFailure("Cannot create a scroll event") }
        event.location = location
        event.post(tap: .cghidEventTap)
    }

    static func type(_ text: String, toPID pid: Int32) throws {
        for chunk in TextChunking.chunks(of: text, maxUTF16Units: maxUTF16UnitsPerEvent) {
            let units = Array(chunk.utf16)
            for isKeyDown in [true, false] {
                let event = try keyboardEvent(virtualKey: 0, isKeyDown: isKeyDown)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                event.postToPid(pid)
            }
        }
    }

    static func pressKey(_ key: Key, modifiers: [Modifier], toPID pid: Int32) throws {
        let flags = CGEventFlags(rawValue: modifiers.reduce(0) { $0 | $1.eventFlagMask })
        for isKeyDown in [true, false] {
            let event = try keyboardEvent(virtualKey: key.macKeyCode, isKeyDown: isKeyDown)
            event.flags = flags
            event.postToPid(pid)
        }
    }

    private static func keyboardEvent(virtualKey: UInt16, isKeyDown: Bool) throws -> CGEvent {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: virtualKey, keyDown: isKeyDown) else {
            throw MacUIError.internalFailure("Cannot create a keyboard event")
        }
        return event
    }

    private static func post(mouseEvent type: CGEventType, at location: CGPoint) throws {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: location, mouseButton: .left)
        else { throw MacUIError.internalFailure("Cannot create a mouse event") }
        event.post(tap: .cghidEventTap)
    }
}
