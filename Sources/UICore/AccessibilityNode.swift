import Foundation

public struct Point: Equatable, Codable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct Size: Equatable, Codable, Sendable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

/// A rectangle in points. Screen frames have their origin at the top left of the main display.
public struct Frame: Equatable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public static let zero = Frame(x: 0, y: 0, width: 0, height: 0)

    public var center: Point { Point(x: x + width / 2, y: y + height / 2) }

    public func contains(_ point: Point) -> Bool {
        point.x >= x && point.x < x + width && point.y >= y && point.y < y + height
    }

    public var area: Double { width * height }

    /// The rectangle both frames cover, or nil when they only touch or do not meet.
    public func intersection(_ other: Frame) -> Frame? {
        let left = max(x, other.x)
        let top = max(y, other.y)
        let right = min(x + width, other.x + other.width)
        let bottom = min(y + height, other.y + other.height)
        guard right > left, bottom > top else { return nil }
        return Frame(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// The frame grown by `margin` on every side.
    public func expanded(by margin: Double) -> Frame {
        Frame(x: x - margin, y: y - margin, width: width + 2 * margin, height: height + 2 * margin)
    }

    /// Whether `other` lies entirely inside this frame.
    public func covers(_ other: Frame) -> Bool {
        other.x >= x && other.y >= y && other.x + other.width <= x + width && other.y + other.height <= y + height
    }

    /// The smallest rectangle that holds both frames.
    public func union(_ other: Frame) -> Frame {
        let left = min(x, other.x)
        let top = min(y, other.y)
        return Frame(
            x: left, y: top, width: max(x + width, other.x + other.width) - left,
            height: max(y + height, other.y + other.height) - top)
    }
}

public struct AccessibilityNode: Equatable, Codable, Sendable {
    public var role: String
    public var subrole: String?
    public var identifier: String?
    public var label: String?
    public var value: String?
    public var frame: Frame
    public var enabled: Bool
    /// True for the element with the keyboard focus; only a live app's tree says so.
    public var focused: Bool?
    public var children: [AccessibilityNode]

    public init(
        role: String, subrole: String? = nil, identifier: String? = nil, label: String? = nil,
        value: String? = nil, frame: Frame = .zero, enabled: Bool = true, children: [AccessibilityNode] = []
    ) {
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.label = label
        self.value = value
        self.frame = frame
        self.enabled = enabled
        self.children = children
    }

    /// The label a client matches on: the description, else the title, else (static text only) the value,
    /// because SwiftUI `Text` on macOS exposes its string only as the value.
    public static func label(role: String, description: String?, title: String?, value: String?) -> String? {
        description ?? title ?? (role == staticTextRole ? value : nil)
    }

    private static let staticTextRole = "AXStaticText"

    /// This node and all its descendants in document order (parents before children).
    public func flattened() -> [AccessibilityNode] {
        [self] + children.flatMap { $0.flattened() }
    }

    /// The same tree with every frame replaced by `transform` of it.
    public func mappingFrames(_ transform: (Frame) -> Frame) -> AccessibilityNode {
        var copy = self
        copy.frame = transform(frame)
        copy.children = children.map { $0.mappingFrames(transform) }
        return copy
    }

    /// The same tree with nodes deeper than `maxDepth` levels dropped; the node itself is level 1.
    public func truncated(toDepth maxDepth: Int) -> AccessibilityNode {
        var copy = self
        copy.children = maxDepth <= 1 ? [] : children.map { $0.truncated(toDepth: maxDepth - 1) }
        return copy
    }
}

/// JSON shared by macui's output and mac-run's `tree` result: sorted, snake_case keys.
public enum UICoreJSON {
    public static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try encoder.encode(value)
    }
}
