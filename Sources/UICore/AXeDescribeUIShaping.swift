import Foundation

/// Turns the JSON printed by `axe describe-ui` into `AccessibilityNode`s.
public enum AXeDescribeUIShaping {
    public struct Failure: Error, Equatable, CustomStringConvertible {
        public let description: String
    }

    /// Accepts the array of root nodes AXe prints, or a single root object.
    public static func shape(json: Data) throws -> [AccessibilityNode] {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: json)
        } catch {
            throw Failure(description: "describe-ui output is not JSON: \(error.localizedDescription)")
        }
        if let objects = parsed as? [[String: Any]] { return objects.map(shapeNode) }
        if let object = parsed as? [String: Any] { return [shapeNode(object)] }
        throw Failure(description: "describe-ui output is neither a JSON array nor an object")
    }

    private static func shapeNode(_ object: [String: Any]) -> AccessibilityNode {
        AccessibilityNode(
            role: nonEmptyText(object["role"]) ?? nonEmptyText(object["type"]) ?? "unknown",
            subrole: nonEmptyText(object["subrole"]),
            identifier: nonEmptyText(object["AXUniqueId"]) ?? nonEmptyText(object["AXIdentifier"]),
            label: nonEmptyText(object["AXLabel"]) ?? nonEmptyText(object["title"]),
            value: nonEmptyText(object["AXValue"]),
            frame: shapeFrame(object["frame"] as? [String: Any]),
            enabled: (object["enabled"] as? Bool) ?? true,
            children: ((object["children"] as? [[String: Any]]) ?? []).map(shapeNode)
        )
    }

    private static func shapeFrame(_ object: [String: Any]?) -> Frame {
        guard let object else { return .zero }
        func number(_ key: String) -> Double { (object[key] as? NSNumber)?.doubleValue ?? 0 }
        return Frame(x: number("x"), y: number("y"), width: number("width"), height: number("height"))
    }

    private static func nonEmptyText(_ value: Any?) -> String? {
        let text: String?
        if let string = value as? String {
            text = string
        } else if let number = value as? NSNumber {
            text = number.stringValue
        } else {
            text = nil
        }
        return text?.isEmpty == false ? text : nil
    }
}
