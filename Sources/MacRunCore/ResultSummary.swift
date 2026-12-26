import Foundation

// MARK: - Summary model (JSON contract read by the TypeScript client)

public struct TestCounts: Codable, Equatable, Sendable {
    public var total: Int
    public var passed: Int
    public var failed: Int
    public var skipped: Int
    public var expectedFailures: Int
    /// Tests that ran and left part of their checks out; not counted as passed. Only a `hidden-ui` job has any.
    public var incomplete: Int?

    public init(total: Int, passed: Int, failed: Int, skipped: Int, expectedFailures: Int, incomplete: Int? = nil) {
        self.total = total
        self.passed = passed
        self.failed = failed
        self.skipped = skipped
        self.expectedFailures = expectedFailures
        self.incomplete = incomplete
    }

    enum CodingKeys: String, CodingKey {
        case total, passed, failed, skipped, incomplete
        case expectedFailures = "expected_failures"
    }
}

public struct TestFailure: Codable, Equatable, Sendable {
    public var test: String
    public var target: String?
    public var message: String
    public var file: String?
    public var line: Int?

    public init(test: String, target: String? = nil, message: String, file: String? = nil, line: Int? = nil) {
        self.test = test
        self.target = target
        self.message = message
        self.file = file
        self.line = line
    }
}

/// A test that ran without a failure but left part of its checks out.
public struct IncompleteTest: Codable, Equatable, Sendable {
    public var test: String
    public var target: String
    public var reason: String
}

public struct BuildIssue: Codable, Equatable, Sendable {
    public var message: String
    public var file: String?
    public var line: Int?

    public init(message: String, file: String? = nil, line: Int? = nil) {
        self.message = message
        self.file = file
        self.line = line
    }
}

public struct ResultSummary: Codable, Equatable, Sendable {
    /// Nil for build-only jobs.
    public var counts: TestCounts?
    public var failures: [TestFailure]
    public var buildErrors: [BuildIssue]
    public var logExcerpt: [String]
    /// Paths relative to the job's results directory.
    public var failureScreenshots: [String]
    /// JPEG previews of the failure screenshots, relative to the results directory; nil when there are none.
    public var failurePreviews: [String]?
    /// Things the user should know that did not fail the job; nil when there are none.
    public var warnings: [String]?
    /// Nil when no test was left incomplete.
    public var incomplete: [IncompleteTest]?

    public init(
        counts: TestCounts? = nil,
        failures: [TestFailure] = [],
        buildErrors: [BuildIssue] = [],
        logExcerpt: [String] = [],
        failureScreenshots: [String] = [],
        failurePreviews: [String]? = nil,
        warnings: [String]? = nil,
        incomplete: [IncompleteTest]? = nil
    ) {
        self.counts = counts
        self.failures = failures
        self.buildErrors = buildErrors
        self.logExcerpt = logExcerpt
        self.failureScreenshots = failureScreenshots
        self.failurePreviews = failurePreviews
        self.warnings = warnings
        self.incomplete = incomplete
    }

    enum CodingKeys: String, CodingKey {
        case counts, failures, warnings, incomplete
        case buildErrors = "build_errors"
        case logExcerpt = "log_excerpt"
        case failureScreenshots = "failure_screenshots"
        case failurePreviews = "failure_previews"
    }
}

// MARK: - xcresulttool command lines

public enum XcresultTool {
    public static let xcrunPath = "/usr/bin/xcrun"

    public static func testSummaryArguments(bundle: URL) -> [String] {
        ["xcresulttool", "get", "test-results", "summary", "--path", bundle.path, "--compact"]
    }

    public static func testsArguments(bundle: URL) -> [String] {
        ["xcresulttool", "get", "test-results", "tests", "--path", bundle.path, "--compact"]
    }

    public static func buildResultsArguments(bundle: URL) -> [String] {
        ["xcresulttool", "get", "build-results", "--path", bundle.path, "--compact"]
    }

    /// Exports every attachment: `--only-failures` drops the screen recording UI tests attach on failure,
    /// because xcresulttool does not mark it as associated with the failure. Attachments of passing
    /// tests are not kept in the bundle (the xctestrun's attachment lifetime is deleteOnSuccess).
    public static func exportAttachmentsArguments(bundle: URL, outputDirectory: URL) -> [String] {
        ["xcresulttool", "export", "attachments", "--path", bundle.path, "--output-path", outputDirectory.path]
    }
}

// MARK: - Parsing

public enum ResultParsingError: Error, Equatable, CustomStringConvertible {
    case malformed(source: String, reason: String)

    public var description: String {
        switch self {
        case .malformed(let source, let reason):
            return "Cannot parse \(source): \(reason)"
        }
    }
}

/// A file `xcresulttool export attachments` wrote for a failed test.
public struct FailureAttachment: Equatable, Sendable {
    /// As the manifest names the test; nil when it does not.
    public var testIdentifier: String?
    /// Relative to the job's results directory.
    public var path: String

    public init(testIdentifier: String?, path: String) {
        self.testIdentifier = testIdentifier
        self.path = path
    }
}

/// The result of one test case in the tests tree.
public enum TestCaseResult: Equatable, Sendable {
    case passed, failed, skipped
    /// Expected failures and results xcresulttool does not name.
    case other
}

public enum ResultParsing {
    private static let maximumErrorLines = 40
    private static let tailLineCount = 40
    private static let logErrorMarkers = ["error:", "** BUILD FAILED", "** TEST FAILED"]
    private static let mediaFileExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "mp4", "mov"]

    public static func testCounts(fromSummary data: Data) throws -> TestCounts {
        let summary = try decode(TestSummaryDocument.self, from: data, source: "test summary")
        return TestCounts(
            total: summary.totalTestCount,
            passed: summary.passedTests,
            failed: summary.failedTests,
            skipped: summary.skippedTests,
            expectedFailures: summary.expectedFailures
        )
    }

    /// One failure per "Failure Message" node of every failed test case. The summary's own failure list
    /// has no file or line; the tests tree carries them in `sourceLocation`.
    public static func testFailures(fromTests data: Data) throws -> [TestFailure] {
        let document = try decode(TestTreeDocument.self, from: data, source: "test results tree")
        return document.testNodes
            .flatMap { collectTestCases(in: $0, bundleName: nil) }
            .filter { $0.node.result == "Failed" }
            .flatMap(makeFailures)
    }

    /// The result of every test case, by the identifier `testFailures` reports it under. A test case that
    /// occurs more than once counts as failed when any occurrence failed.
    public static func testCaseResults(fromTests data: Data) throws -> [String: TestCaseResult] {
        let document = try decode(TestTreeDocument.self, from: data, source: "test results tree")
        var results: [String: TestCaseResult] = [:]
        for testCase in document.testNodes.flatMap({ collectTestCases(in: $0, bundleName: nil) }) {
            let result = parseTestCaseResult(testCase.node.result)
            if results[testCase.identifier] != .failed { results[testCase.identifier] = result }
        }
        return results
    }

    public static func buildErrors(fromBuildResults data: Data) throws -> [BuildIssue] {
        let results = try decode(BuildResultsDocument.self, from: data, source: "build results")
        return results.errors.map { error in
            let location = error.sourceURL.flatMap(parseSourceLocation)
            return BuildIssue(message: error.message, file: location?.file, line: location?.line)
        }
    }

    /// The media files of the manifest, each with the test it belongs to.
    public static func failureAttachments(fromManifest data: Data, attachmentsDirectoryName: String) throws -> [FailureAttachment] {
        let tests = try decode([AttachmentManifestTest].self, from: data, source: "attachments manifest")
        return tests.flatMap { test in
            test.attachments
                .map(\.exportedFileName)
                .filter { mediaFileExtensions.contains(URL(fileURLWithPath: $0).pathExtension.lowercased()) }
                .map { FailureAttachment(testIdentifier: test.testIdentifier, path: "\(attachmentsDirectoryName)/\($0)") }
        }
    }

    /// Passed is total minus failed and skipped, since XCTest's xunit file has no passed counter.
    public static func xunitSummary(from documents: [Data]) throws -> (counts: TestCounts, failures: [TestFailure]) {
        var testCases: [XunitTestCase] = []
        for document in documents {
            testCases += try XunitReader.readTestCases(from: document)
        }

        let failedCount = testCases.filter { !$0.failureMessages.isEmpty }.count
        let skippedCount = testCases.filter(\.isSkipped).count
        let counts = TestCounts(
            total: testCases.count,
            passed: testCases.count - failedCount - skippedCount,
            failed: failedCount,
            skipped: skippedCount,
            expectedFailures: 0
        )
        let failures = testCases.flatMap { testCase in
            testCase.failureMessages.map { message in
                TestFailure(
                    test: "\(testCase.className)/\(testCase.name)",
                    target: testCase.className.components(separatedBy: ".").first,
                    message: message
                )
            }
        }
        return (counts, failures)
    }

    /// Up to 40 lines containing an error marker, then the last 40 lines, each once, in log order.
    public static func logExcerpt(fromLog text: String) -> [String] {
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        let errorIndices = lines.indices
            .filter { index in logErrorMarkers.contains { lines[index].contains($0) } }
            .prefix(maximumErrorLines)
        let tailIndices = lines.indices.suffix(tailLineCount)
        return Set(errorIndices).union(tailIndices).sorted().map { lines[$0] }
    }

    // MARK: Helpers

    private static func decode<Document: Decodable>(_ type: Document.Type, from data: Data, source: String) throws -> Document {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw ResultParsingError.malformed(source: source, reason: String(describing: error))
        }
    }

    private struct TestCaseNode {
        let identifier: String
        let bundleName: String?
        let node: TestNode
    }

    private static func collectTestCases(in node: TestNode, bundleName: String?) -> [TestCaseNode] {
        if node.nodeType == "Test Case" {
            let caseIdentifier = node.nodeIdentifier ?? node.name
            let identifier = bundleName.map { "\($0)/\(caseIdentifier)" } ?? caseIdentifier
            return [TestCaseNode(identifier: identifier, bundleName: bundleName, node: node)]
        }
        let isTestBundle = node.nodeType == "Unit test bundle" || node.nodeType == "UI test bundle"
        let childBundleName = isTestBundle ? node.name : bundleName
        return (node.children ?? []).flatMap { collectTestCases(in: $0, bundleName: childBundleName) }
    }

    private static func parseTestCaseResult(_ result: String?) -> TestCaseResult {
        switch result {
        case "Passed": .passed
        case "Failed": .failed
        case "Skipped": .skipped
        default: .other
        }
    }

    private static func makeFailures(forTestCase testCase: TestCaseNode) -> [TestFailure] {
        let failureMessages = findFailureMessages(in: testCase.node)

        guard !failureMessages.isEmpty else {
            return [
                TestFailure(
                    test: testCase.identifier, target: testCase.bundleName, message: "Test failed without a failure message")
            ]
        }
        return failureMessages.map { message in
            TestFailure(
                test: testCase.identifier,
                target: testCase.bundleName,
                message: message.name,
                file: message.sourceLocation?.filePath,
                line: message.sourceLocation?.lineNumber
            )
        }
    }

    private static func findFailureMessages(in node: TestNode) -> [TestNode] {
        (node.children ?? []).flatMap { child in
            child.nodeType == "Failure Message" ? [child] : findFailureMessages(in: child)
        }
    }

    /// Source URLs look like `file:///path/File.swift#StartingLineNumber=1&...`.
    private static func parseSourceLocation(_ sourceURL: String) -> (file: String, line: Int?)? {
        guard let components = URLComponents(string: sourceURL), !components.path.isEmpty else { return nil }
        let line = components.fragment?
            .split(separator: "&")
            .compactMap { parameter -> Int? in
                let nameAndValue = parameter.split(separator: "=", maxSplits: 1)
                guard nameAndValue.count == 2, nameAndValue[0] == "StartingLineNumber" else { return nil }
                return Int(nameAndValue[1])
            }
            .first
        return (components.path, line)
    }
}

// MARK: - xcresulttool JSON documents

private struct TestSummaryDocument: Decodable {
    let totalTestCount: Int
    let passedTests: Int
    let failedTests: Int
    let skippedTests: Int
    let expectedFailures: Int
}

private struct TestTreeDocument: Decodable {
    let testNodes: [TestNode]
}

private struct TestNode: Decodable {
    struct SourceLocation: Decodable {
        let filePath: String?
        let lineNumber: Int?
    }

    let name: String
    let nodeType: String
    let nodeIdentifier: String?
    let result: String?
    let sourceLocation: SourceLocation?
    let children: [TestNode]?
}

private struct BuildResultsDocument: Decodable {
    struct Issue: Decodable {
        let message: String
        let sourceURL: String?
    }

    let errors: [Issue]
}

private struct AttachmentManifestTest: Decodable {
    struct Attachment: Decodable {
        let exportedFileName: String
    }

    let testIdentifier: String?
    let attachments: [Attachment]
}

// MARK: - xunit XML

private struct XunitTestCase {
    let className: String
    let name: String
    var failureMessages: [String] = []
    var isSkipped = false
}

/// Collects `<testcase>` elements; a `<failure>` or `<error>` child marks the case failed and
/// a `<skipped>` child marks it skipped.
private final class XunitReader: NSObject, XMLParserDelegate {
    private var testCases: [XunitTestCase] = []
    private var openTestCase: XunitTestCase?

    static func readTestCases(from document: Data) throws -> [XunitTestCase] {
        let reader = XunitReader()
        let parser = XMLParser(data: document)
        parser.delegate = reader
        guard parser.parse() else {
            let reason = parser.parserError?.localizedDescription ?? "unknown XML error"
            throw ResultParsingError.malformed(source: "xunit XML", reason: reason)
        }
        return reader.testCases
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String]
    ) {
        switch elementName {
        case "testcase":
            openTestCase = XunitTestCase(className: attributes["classname"] ?? "", name: attributes["name"] ?? "")
        case "failure", "error":
            openTestCase?.failureMessages.append(attributes["message"] ?? elementName)
        case "skipped":
            openTestCase?.isSkipped = true
        default:
            break
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?
    ) {
        guard elementName == "testcase", let finishedTestCase = openTestCase else { return }
        testCases.append(finishedTestCase)
        openTestCase = nil
    }
}
