// XCUITest's accessibility audit, run by the copy on itself.
import AppKit
import UICore
import XCDriverCore
import XCTest

extension XCUIApplication {
    /// Apple's audit, run by the copy on itself. As in XCUITest, each finding that `handler` does not let through
    /// fails the test.
    func performAccessibilityAudit(
        for types: XCUIAccessibilityAuditType = .all, file: StaticString = #filePath, line: UInt = #line,
        _ handler: ((XCUIAccessibilityAuditIssue) throws -> Bool)? = nil
    ) throws {
        guard let copy else { return XCTFail("The audit runs before a hidden copy was launched", file: file, line: line) }
        for finding in copy.audit(types.engineNames, file: file, line: line) ?? [] {
            let element = finding.frame.flatMap { self.element(at: $0, identifier: finding.identifier, of: finding.type) }
            // A test's handler may let a finding without an element through, so one whose element is lost fails here.
            if element == nil, finding.frame != nil, finding.type != XCUIAccessibilityAuditType.parentChildName {
                XCTFail("No element of the tree for the audit finding \(finding)", file: file, line: line)
            }
            let issue = XCUIAccessibilityAuditIssue(finding, element: element)
            if try handler?(issue) != true {
                XCTFail("\(issue.compactDescription): \(issue.detailedDescription)", file: file, line: line)
            }
        }
    }

    /// The element of a finding, found by its frame and identifier.
    private func element(at frame: Frame, identifier: String, of type: String) -> XCUIElement? {
        // As under XCUITest, a parent/child finding names no element.
        if type == XCUIAccessibilityAuditType.parentChildName { return nil }
        let isIt = NSPredicate { object, _ in
            guard let node = (object as? NodeProxy)?.node else { return false }
            return isSameFrame(node.frame, frame) && node.identifier == identifier
        }
        // Of elements with one frame, as a window and its root view, the engine means the inner one.
        return XCUIElementQuery(self, [.descendants(.any), .predicate(isIt)], TestSourceOrigin()).allElementsBoundByIndex.last
    }
}

/// Whether the engine's frame and the tree's are one place; they round differently.
func isSameFrame(_ frame: CGRect, _ engine: Frame) -> Bool {
    abs(frame.minX - engine.x) <= 1 && abs(frame.minY - engine.y) <= 1
        && abs(frame.width - engine.width) <= 1 && abs(frame.height - engine.height) <= 1
}

/// The audit types of XCUITest, with its raw values.
struct XCUIAccessibilityAuditType: OptionSet {
    let rawValue: UInt64
    static let contrast = Self(rawValue: 1 << 0), elementDetection = Self(rawValue: 1 << 1),
        hitRegion = Self(rawValue: 1 << 2), sufficientElementDescription = Self(rawValue: 1 << 3),
        dynamicType = Self(rawValue: 1 << 16), action = Self(rawValue: 1 << 32), parentChild = Self(rawValue: 1 << 33)
    /// As in XCUITest, every bit: on macOS, every type that macOS audits.
    static let all = Self(rawValue: ~0)
    private static let typesWithNames: Self = [
        .contrast, .elementDetection, .hitRegion, .sufficientElementDescription, .dynamicType, .action, .parentChild,
    ]

    /// The engine's names of the types that macOS audits.
    private static let names: [(type: Self, name: String)] = [
        (.contrast, "testTypeContrast"), (.elementDetection, "testTypeElementDetection"),
        (.hitRegion, "testTypeHitRegion"), (.sufficientElementDescription, "testTypeSufficientElementDescription"),
        (.action, "testTypeAction"), (.parentChild, parentChildName),
    ]
    static let parentChildName = "testTypeParentChild"

    /// A type that XCUITest has and macOS does not audit, asked for by name, is passed on for the copy to refuse.
    var engineNames: [String] {
        // A set made from `all` also holds bits that no type has.
        let isDynamicTypeAskedByName = contains(.dynamicType) && isSubset(of: Self.typesWithNames)
        return Self.names.filter { contains($0.type) }.map(\.name) + (isDynamicTypeAskedByName ? ["testTypeDynamicType"] : [])
    }

    /// The type of one of the engine's names; no type for a name XCUITest does not have.
    init(engineName: String) { self = Self.names.first { $0.name == engineName }?.type ?? [] }

    init(rawValue: UInt64) { self.rawValue = rawValue }
}

struct XCUIAccessibilityAuditIssue {
    let auditType: XCUIAccessibilityAuditType
    let element: XCUIElement?
    let compactDescription: String
    let detailedDescription: String

    init(_ finding: AuditFinding, element: XCUIElement?) {
        auditType = XCUIAccessibilityAuditType(engineName: finding.type)
        self.element = element
        compactDescription = finding.summary
        detailedDescription = finding.details
    }
}
