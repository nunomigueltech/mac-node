import Foundation
import Testing

@testable import MacRunCore

// Samples below are trimmed output of xcresulttool 25407 and `swift test --xunit-output`,
// captured from a failing iOS Simulator run of the fixture app (UI test expecting "Count: 2").

private let failingRunSummary = Data(
    """
    {
      "devicesAndConfigurations" : [
        {
          "expectedFailures" : 0,
          "failedTests" : 1,
          "passedTests" : 2,
          "skippedTests" : 0
        }
      ],
      "expectedFailures" : 0,
      "failedTests" : 1,
      "passedTests" : 2,
      "result" : "Failed",
      "skippedTests" : 0,
      "testFailures" : [
        {
          "failureText" : "XCTAssertEqual failed: (\\"Count: 1\\") is not equal to (\\"Count: 2\\")",
          "targetName" : "MacNodeFixtureUITests",
          "testIdentifierString" : "MacNodeFixtureUITests/testIncrementUpdatesLabel()",
          "testName" : "testIncrementUpdatesLabel()"
        }
      ],
      "totalTestCount" : 3
    }
    """.utf8
)

private let failingRunTests = Data(
    """
    {
      "testNodes" : [
        {
          "children" : [
            {
              "children" : [
                {
                  "children" : [
                    {
                      "children" : [
                        {
                          "name" : "testStartsAtZero()",
                          "nodeIdentifier" : "CounterTests/testStartsAtZero()",
                          "nodeType" : "Test Case",
                          "result" : "Passed"
                        }
                      ],
                      "name" : "CounterTests",
                      "nodeType" : "Test Suite",
                      "result" : "Passed"
                    }
                  ],
                  "name" : "MacNodeFixtureTests",
                  "nodeType" : "Unit test bundle",
                  "result" : "Passed"
                },
                {
                  "children" : [
                    {
                      "children" : [
                        {
                          "children" : [
                            {
                              "name" : "XCTAssertEqual failed: (\\"Count: 1\\") is not equal to (\\"Count: 2\\")",
                              "nodeType" : "Failure Message",
                              "sourceLocation" : {
                                "filePath" : "/path/fx/MacNodeFixtureUITests/MacNodeFixtureUITests.swift",
                                "lineNumber" : 15
                              }
                            }
                          ],
                          "name" : "testIncrementUpdatesLabel()",
                          "nodeIdentifier" : "MacNodeFixtureUITests/testIncrementUpdatesLabel()",
                          "nodeType" : "Test Case",
                          "result" : "Failed"
                        }
                      ],
                      "name" : "MacNodeFixtureUITests",
                      "nodeType" : "Test Suite",
                      "result" : "Failed"
                    }
                  ],
                  "name" : "MacNodeFixtureUITests",
                  "nodeType" : "UI test bundle",
                  "result" : "Failed"
                }
              ],
              "name" : "MacNodeFixture",
              "nodeType" : "Test Plan",
              "result" : "Failed"
            }
          ],
          "name" : "MacNodeFixture",
          "nodeType" : "Test Plan",
          "result" : "Failed"
        }
      ]
    }
    """.utf8
)

private let failingBuildResults = Data(
    """
    {
      "actionTitle" : "Build \\"MacNodeFixture\\"",
      "errorCount" : 1,
      "errors" : [
        {
          "className" : "DVTTextDocumentLocation",
          "issueType" : "Swift Compiler Error",
          "message" : "Cannot convert value of type 'String' to specified type 'Int'",
          "sourceURL" : "file:///path/fx/MacNodeFixture/Counter.swift#EndingColumnNumber=18&EndingLineNumber=1&StartingColumnNumber=18&StartingLineNumber=1&Timestamp=818922493.449677"
        }
      ],
      "status" : "failed",
      "warnings" : [

      ]
    }
    """.utf8
)

private let attachmentsManifest = Data(
    """
    [
      {
        "attachments" : [
          {
            "exportedFileName" : "EE689931-9A15-470E-B29E-C2EBE48F7B63",
            "isAssociatedWithFailure" : false,
            "suggestedHumanReadableName" : "Synthesized Event 2026-12-13 at 10.27.47 PM"
          },
          {
            "exportedFileName" : "3BAF4682-8D1A-4D4C-B00E-DBD1C7350176.mp4",
            "isAssociatedWithFailure" : false,
            "suggestedHumanReadableName" : "Screen Recording 2026-12-13 at 10.27.42 PM.mp4"
          }
        ],
        "testIdentifier" : "MacNodeFixtureUITests/testIncrementUpdatesLabel()"
      }
    ]
    """.utf8
)

private let passingXCTestXunit = Data(
    """
    <?xml version="1.0" encoding="UTF-8"?>

    <testsuites>
    <testsuite name="TestResults" errors="0" tests="2" failures="0" time="0.7474907500000001">
    <testcase classname="FixtureKitTests.GreetingXCTests" name="testGreetingIncludesName" time="0.373744416">
    </testcase>
    <testcase classname="FixtureKitTests.GreetingXCTests" name="testGreetingPerformance" time="0.373746334">
    </testcase>
    </testsuite>
    </testsuites>
    """.utf8
)

private let passingSwiftTestingXunit = Data(
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <testsuites>
      <testsuite name="TestResults" errors="0" tests="1" failures="0" skipped="0" time="0.000242958">
        <testcase classname="FixtureKitTests" name="greetingIncludesNameInSwiftTesting()" time="0.000121167" />
      </testsuite>
    </testsuites>
    """.utf8
)

private let failingXCTestXunit = Data(
    """
    <?xml version="1.0" encoding="UTF-8"?>

    <testsuites>
    <testsuite name="TestResults" errors="0" tests="2" failures="1" time="0.693478833">
    <testcase classname="FixtureKitTests.GreetingXCTests" name="testGreetingPerformance" time="0.34672825">
    </testcase>
    <testcase classname="FixtureKitTests.GreetingXCTests" name="testGreetingIncludesName" time="0.346750583">
    <failure message="failure"></failure>
    </testcase>
    </testsuite>
    </testsuites>
    """.utf8
)

private let failingSwiftTestingXunit = Data(
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <testsuites>
      <testsuite name="TestResults" errors="0" tests="1" failures="1" skipped="0" time="0.000764">
        <testcase classname="FixtureKitTests" name="greetingIncludesNameInSwiftTesting()" time="0.000654375" >
          <failure message="Expectation failed: greeting(for: &quot;Grace&quot;) == &quot;Hi, Grace!&quot; (error)" />
        </testcase>
      </testsuite>
    </testsuites>
    """.utf8
)

// MARK: - xcresult

@Test
func readsTestCountsFromSummary() throws {
    let counts = try ResultParsing.testCounts(fromSummary: failingRunSummary)

    #expect(counts == TestCounts(total: 3, passed: 2, failed: 1, skipped: 0, expectedFailures: 0))
}

@Test
func readsFailureWithFileLineAndMessageFromTestsTree() throws {
    let failures = try ResultParsing.testFailures(fromTests: failingRunTests)

    #expect(
        failures == [
            TestFailure(
                test: "MacNodeFixtureUITests/MacNodeFixtureUITests/testIncrementUpdatesLabel()",
                target: "MacNodeFixtureUITests",
                message: #"XCTAssertEqual failed: ("Count: 1") is not equal to ("Count: 2")"#,
                file: "/path/fx/MacNodeFixtureUITests/MacNodeFixtureUITests.swift",
                line: 15
            )
        ]
    )
}

@Test
func reportsNoFailuresWhenEveryTestPassed() throws {
    let passingTests = Data(
        """
        {"testNodes":[{"children":[{"children":[{"name":"testStartsAtZero()","nodeIdentifier":"CounterTests/testStartsAtZero()","nodeType":"Test Case","result":"Passed"}],"name":"MacNodeFixtureTests","nodeType":"Unit test bundle","result":"Passed"}],"name":"MacNodeFixture","nodeType":"Test Plan","result":"Passed"}]}
        """.utf8
    )

    #expect(try ResultParsing.testFailures(fromTests: passingTests).isEmpty)
}

@Test
func readsBuildErrorWithFileAndLine() throws {
    let errors = try ResultParsing.buildErrors(fromBuildResults: failingBuildResults)

    #expect(
        errors == [
            BuildIssue(
                message: "Cannot convert value of type 'String' to specified type 'Int'",
                file: "/path/fx/MacNodeFixture/Counter.swift",
                line: 1
            )
        ]
    )
}

@Test
func readsBuildErrorWithoutSourceLocation() throws {
    let data = Data(#"{"errors":[{"message":"Signing for \"App\" requires a development team."}]}"#.utf8)

    let errors = try ResultParsing.buildErrors(fromBuildResults: data)

    #expect(errors == [BuildIssue(message: #"Signing for "App" requires a development team."#)])
}

@Test
func listsExportedMediaOfFailedTestsRelativeToTheResultsDirectory() throws {
    let attachments = try ResultParsing.failureAttachments(fromManifest: attachmentsManifest, attachmentsDirectoryName: "attachments")

    #expect(
        attachments == [
            FailureAttachment(
                testIdentifier: "MacNodeFixtureUITests/testIncrementUpdatesLabel()",
                path: "attachments/3BAF4682-8D1A-4D4C-B00E-DBD1C7350176.mp4")
        ])
}

@Test
func readsTheResultOfEveryTestCase() throws {
    let results = try ResultParsing.testCaseResults(fromTests: failingRunTests)

    #expect(
        results == [
            "MacNodeFixtureTests/CounterTests/testStartsAtZero()": .passed,
            "MacNodeFixtureUITests/MacNodeFixtureUITests/testIncrementUpdatesLabel()": .failed,
        ])
}

@Test
func reportsMalformedXcresultJSON() {
    #expect(throws: ResultParsingError.self) {
        try ResultParsing.testCounts(fromSummary: Data("[]".utf8))
    }
}

@Test
func buildsXcresulttoolArgumentsForABundle() {
    let bundle = URL(fileURLWithPath: "/results/run.xcresult")
    let attachments = URL(fileURLWithPath: "/results/attachments")

    #expect(XcresultTool.testSummaryArguments(bundle: bundle).prefix(4) == ["xcresulttool", "get", "test-results", "summary"])
    #expect(XcresultTool.testsArguments(bundle: bundle).contains("tests"))
    #expect(XcresultTool.buildResultsArguments(bundle: bundle).contains("build-results"))
    #expect(
        XcresultTool.exportAttachmentsArguments(bundle: bundle, outputDirectory: attachments)
            == ["xcresulttool", "export", "attachments", "--path", "/results/run.xcresult", "--output-path", "/results/attachments"]
    )
}

// MARK: - xunit

@Test
func summarizesPassingXunitDocumentsFromBothFrameworks() throws {
    let (counts, failures) = try ResultParsing.xunitSummary(from: [passingXCTestXunit, passingSwiftTestingXunit])

    #expect(counts == TestCounts(total: 3, passed: 3, failed: 0, skipped: 0, expectedFailures: 0))
    #expect(failures.isEmpty)
}

@Test
func summarizesFailingXunitDocumentsFromBothFrameworks() throws {
    let (counts, failures) = try ResultParsing.xunitSummary(from: [failingXCTestXunit, failingSwiftTestingXunit])

    #expect(counts == TestCounts(total: 3, passed: 1, failed: 2, skipped: 0, expectedFailures: 0))
    #expect(
        failures == [
            TestFailure(
                test: "FixtureKitTests.GreetingXCTests/testGreetingIncludesName",
                target: "FixtureKitTests",
                message: "failure"
            ),
            TestFailure(
                test: "FixtureKitTests/greetingIncludesNameInSwiftTesting()",
                target: "FixtureKitTests",
                message: #"Expectation failed: greeting(for: "Grace") == "Hi, Grace!" (error)"#
            ),
        ]
    )
}

@Test
func countsSkippedXunitTestCases() throws {
    let document = Data(
        """
        <testsuites><testsuite name="TestResults"><testcase classname="Kit" name="isSkipped()"><skipped/></testcase></testsuite></testsuites>
        """.utf8
    )

    let (counts, _) = try ResultParsing.xunitSummary(from: [document])

    #expect(counts == TestCounts(total: 1, passed: 0, failed: 0, skipped: 1, expectedFailures: 0))
}

@Test
func rejectsMalformedXunit() {
    #expect(throws: ResultParsingError.self) {
        try ResultParsing.xunitSummary(from: [Data("<testsuites><testcase".utf8)])
    }
}

// MARK: - log excerpt

@Test
func excerptOfShortLogIsTheWholeLog() {
    #expect(ResultParsing.logExcerpt(fromLog: "one\ntwo\nthree\n") == ["one", "two", "three"])
}

@Test
func excerptKeepsErrorLinesFromTheMiddleOfALongLogInOrder() {
    let lines = (1...200).map { $0 == 50 ? "File.swift:1: error: boom" : "line \($0)" }

    let excerpt = ResultParsing.logExcerpt(fromLog: lines.joined(separator: "\n"))

    #expect(excerpt.count == 41)
    #expect(excerpt.first == "File.swift:1: error: boom")
    #expect(excerpt.last == "line 200")
}

@Test
func excerptDoesNotRepeatErrorLinesThatAreAlsoInTheTail() {
    let lines = (1...100).map { $0 == 90 ? "** BUILD FAILED **" : "line \($0)" }

    let excerpt = ResultParsing.logExcerpt(fromLog: lines.joined(separator: "\n"))

    #expect(excerpt.filter { $0 == "** BUILD FAILED **" }.count == 1)
    #expect(excerpt.count == 40)
}

@Test
func excerptCapsErrorLinesAtForty() {
    let lines = (1...100).map { "error: failure \($0)" } + (1...100).map { "line \($0)" }

    let excerpt = ResultParsing.logExcerpt(fromLog: lines.joined(separator: "\n"))

    #expect(excerpt.count == 80)
    #expect(excerpt.contains("error: failure 40"))
    #expect(!excerpt.contains("error: failure 41"))
}

// MARK: - JSON contract

@Test
func encodesSummaryWithSnakeCaseKeys() throws {
    let summary = ResultSummary(
        counts: TestCounts(total: 3, passed: 2, failed: 1, skipped: 0, expectedFailures: 0),
        failures: [TestFailure(test: "T/C/m()", target: "T", message: "boom", file: "F.swift", line: 7)],
        buildErrors: [BuildIssue(message: "bad", file: "G.swift", line: 2)],
        logExcerpt: ["line"],
        failureScreenshots: ["attachments/a.png"]
    )

    let encoded = try JSONEncoder().encode(summary)
    let root = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    let counts = try #require(root["counts"] as? [String: Any])
    let failure = try #require((root["failures"] as? [[String: Any]])?.first)
    let buildError = try #require((root["build_errors"] as? [[String: Any]])?.first)

    #expect(Set(root.keys) == ["counts", "failures", "build_errors", "log_excerpt", "failure_screenshots"])
    #expect(Set(counts.keys) == ["total", "passed", "failed", "skipped", "expected_failures"])
    #expect(Set(failure.keys) == ["test", "target", "message", "file", "line"])
    #expect(Set(buildError.keys) == ["message", "file", "line"])
}

@Test
func roundTripsSummaryThroughJSON() throws {
    let summary = ResultSummary(buildErrors: [BuildIssue(message: "bad")], logExcerpt: ["x"])

    let decoded = try JSONDecoder().decode(ResultSummary.self, from: JSONEncoder().encode(summary))

    #expect(decoded == summary)
}
