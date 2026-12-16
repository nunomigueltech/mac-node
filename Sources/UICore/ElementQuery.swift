import Foundation

/// Which element a command means: its accessibility identifier or its label, each matched exactly.
public enum ElementQuery: Equatable, Sendable {
    case identifier(String)
    case label(String)

    public var description: String {
        switch self {
        case .identifier(let identifier): "identifier \(identifier.debugDescription)"
        case .label(let label): "label \(label.debugDescription)"
        }
    }

    /// Index of the single match in `nodes` (document order, see `AccessibilityNode.flattened()`).
    public func indexOfSingleMatch(in nodes: [AccessibilityNode]) throws -> Int {
        let matchingIndexes = nodes.indices.filter { isMatch(nodes[$0]) }
        switch matchingIndexes.count {
        case 0: throw MacUIError.invalidInput("No element with \(description) found")
        case 1: return matchingIndexes[0]
        default:
            throw MacUIError.invalidInput(
                "\(matchingIndexes.count) elements have \(description); use --id or coordinates to be specific")
        }
    }

    public func findSingleMatch(in roots: [AccessibilityNode]) throws -> AccessibilityNode {
        let nodes = roots.flatMap { $0.flattened() }
        return nodes[try indexOfSingleMatch(in: nodes)]
    }

    private func isMatch(_ node: AccessibilityNode) -> Bool {
        switch self {
        case .identifier(let identifier): node.identifier == identifier
        case .label(let label): node.label == label
        }
    }
}
