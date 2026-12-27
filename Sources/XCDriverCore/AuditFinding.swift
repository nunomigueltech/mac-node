import UICore

/// One finding of Apple's accessibility audit, as the copy that was audited reports it.
public struct AuditFinding: Equatable, Codable, Sendable {
    /// Every type that the engine of macOS audits.
    public static let allTypes = [
        "testTypeContrast", "testTypeElementDetection", "testTypeHitRegion", "testTypeSufficientElementDescription",
        "testTypeAction", "testTypeParentChild",
    ]

    /// The engine's name of the audit type, such as `testTypeContrast`.
    public var type: String
    public var summary: String
    public var details: String
    /// Empty when the element has none, or when the finding names no element.
    public var identifier: String
    /// The element's frame in screen points from the top left; nil when the engine names no element.
    public var frame: Frame?

    public init(type: String, summary: String, details: String, identifier: String, frame: Frame?) {
        self.type = type
        self.summary = summary
        self.details = details
        self.identifier = identifier
        self.frame = frame
    }
}
