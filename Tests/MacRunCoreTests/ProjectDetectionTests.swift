import Foundation
import Testing

@testable import MacRunCore

@Suite struct ProjectDetectionTests {
    private func makeTree(_ directories: [String]) throws -> URL {
        let root = try makeTemporaryDirectory()
        for directory in directories {
            try FileManager.default.createDirectory(
                at: root.appending(path: directory), withIntermediateDirectories: true)
        }
        return root
    }

    @Test func prefersWorkspaceOverProjectAtSameDepth() throws {
        let root = try makeTree(["apple/CarrelWriter.xcworkspace", "apple/CarrelWriter.xcodeproj"])
        defer { try? FileManager.default.removeItem(at: root) }

        let container = try ProjectDetection.findXcodeContainer(in: root)

        guard case .workspace = container else {
            Issue.record("expected workspace, got \(container)")
            return
        }
        #expect(container.url.path(percentEncoded: false).hasSuffix("/apple/CarrelWriter.xcworkspace"))
        #expect(container.name == "CarrelWriter")
    }

    @Test func shallowerProjectBeatsDeeperWorkspace() throws {
        let root = try makeTree(["App.xcodeproj", "nested/Other.xcworkspace"])
        defer { try? FileManager.default.removeItem(at: root) }

        let container = try ProjectDetection.findXcodeContainer(in: root)

        #expect(container.url.path(percentEncoded: false).hasSuffix("/App.xcodeproj"))
    }

    @Test func reportsTwoWorkspacesAtSameDepthAsAmbiguous() throws {
        let root = try makeTree(["B.xcworkspace", "A.xcworkspace"])
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(throws: ProjectDetectionError.ambiguousContainers(["A.xcworkspace", "B.xcworkspace"])) {
            try ProjectDetection.findXcodeContainer(in: root)
        }
    }

    @Test func reportsEmptyDirectoryAsNoContainer() throws {
        let root = try makeTree([])
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(throws: ProjectDetectionError.noContainer(searchedDirectory: root.path(percentEncoded: false))) {
            try ProjectDetection.findXcodeContainer(in: root)
        }
    }

    @Test func ignoresWorkspaceEmbeddedInProject() throws {
        let root = try makeTree(["X.xcodeproj/project.xcworkspace"])
        defer { try? FileManager.default.removeItem(at: root) }

        let container = try ProjectDetection.findXcodeContainer(in: root)

        #expect(container.url.path(percentEncoded: false).hasSuffix("/X.xcodeproj"))
    }

    @Test(arguments: [".build", "DerivedData", ".hidden", ".git", "Pods", "node_modules", ".swiftpm"])
    func doesNotDescendIntoSkippedDirectory(_ skipped: String) throws {
        let root = try makeTree(["\(skipped)/Inner.xcodeproj"])
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(throws: ProjectDetectionError.noContainer(searchedDirectory: root.path(percentEncoded: false))) {
            try ProjectDetection.findXcodeContainer(in: root)
        }
    }

    @Test func findsContainerAtDepthTwo() throws {
        let root = try makeTree(["a/b/X.xcodeproj"])
        defer { try? FileManager.default.removeItem(at: root) }

        let container = try ProjectDetection.findXcodeContainer(in: root)

        #expect(container.url.path(percentEncoded: false).hasSuffix("/a/b/X.xcodeproj"))
    }

    @Test func ignoresContainerAtDepthThree() throws {
        let root = try makeTree(["a/b/c/X.xcodeproj"])
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(throws: ProjectDetectionError.noContainer(searchedDirectory: root.path(percentEncoded: false))) {
            try ProjectDetection.findXcodeContainer(in: root)
        }
    }

    @Test func requirePackageManifestAcceptsDirectoryWithPackageSwift() throws {
        let root = try makeTree([])
        defer { try? FileManager.default.removeItem(at: root) }
        FileManager.default.createFile(atPath: root.appending(path: "Package.swift").path(percentEncoded: false), contents: Data())

        try ProjectDetection.requirePackageManifest(in: root)
    }

    @Test func requirePackageManifestRejectsDirectoryWithoutPackageSwift() throws {
        let root = try makeTree([])
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(throws: ProjectDetectionError.missingPackageManifest(directory: root.path(percentEncoded: false))) {
            try ProjectDetection.requirePackageManifest(in: root)
        }
    }

    @Test func listArgumentsKeepPackageResolutionOutOfLibrary() {
        let container = XcodeContainer.workspace(URL(filePath: "/src/apple/W.xcworkspace"))

        let arguments = ProjectDetection.listArguments(
            container: container,
            packagesDirectory: URL(filePath: "/pkgs"))

        #expect(arguments == [
            "-list", "-json", "-workspace", "/src/apple/W.xcworkspace",
            "-clonedSourcePackagesDirPath", "/pkgs",
        ])
    }
}

@Suite struct SchemeChoiceTests {
    private let carrelWriter = XcodeContainer.workspace(URL(filePath: "/src/apple/CarrelWriter.xcworkspace"))

    private func workspaceListing(_ schemes: [String], noise: String = "") -> Data {
        let quoted = schemes.map { "\"\($0)\"" }.joined(separator: ",")
        return Data("\(noise){\"workspace\":{\"name\":\"W\",\"schemes\":[\(quoted)]}}".utf8)
    }

    @Test func returnsRequestedSchemeWhenListed() throws {
        let output = workspaceListing(["A", "B"])

        let scheme = try ProjectDetection.chooseScheme(listOutput: output, container: carrelWriter, requested: "B")

        #expect(scheme == "B")
    }

    @Test func rejectsRequestedSchemeThatIsNotListed() {
        let output = workspaceListing(["A", "B"])

        #expect(throws: ProjectDetectionError.schemeNotFound(requested: "C", available: ["A", "B"])) {
            try ProjectDetection.chooseScheme(listOutput: output, container: carrelWriter, requested: "C")
        }
    }

    @Test func prefersSchemeNamedLikeContainer() throws {
        let output = workspaceListing(["CarrelKit", "CarrelStoreCrashProbe", "CarrelWriter"])

        let scheme = try ProjectDetection.chooseScheme(listOutput: output, container: carrelWriter, requested: nil)

        #expect(scheme == "CarrelWriter")
    }

    @Test func returnsOnlySchemeWhenNameDiffers() throws {
        let output = workspaceListing(["Solo"])

        let scheme = try ProjectDetection.chooseScheme(listOutput: output, container: carrelWriter, requested: nil)

        #expect(scheme == "Solo")
    }

    @Test func reportsSeveralUnrelatedSchemesAsAmbiguous() {
        let output = workspaceListing(["A", "B"])

        #expect(throws: ProjectDetectionError.ambiguousSchemes(["A", "B"])) {
            try ProjectDetection.chooseScheme(listOutput: output, container: carrelWriter, requested: nil)
        }
    }

    @Test func toleratesNoiseBeforeJSON() throws {
        let output = workspaceListing(["Solo"], noise: "Resolving packages...\nwarning: something\n")

        let scheme = try ProjectDetection.chooseScheme(listOutput: output, container: carrelWriter, requested: nil)

        #expect(scheme == "Solo")
    }

    @Test func readsSchemesFromProjectShapedJSON() throws {
        let output = Data(#"{"project":{"name":"P","schemes":["P","Other"],"targets":["P"]}}"#.utf8)
        let container = XcodeContainer.project(URL(filePath: "/src/P.xcodeproj"))

        let scheme = try ProjectDetection.chooseScheme(listOutput: output, container: container, requested: nil)

        #expect(scheme == "P")
    }
}
