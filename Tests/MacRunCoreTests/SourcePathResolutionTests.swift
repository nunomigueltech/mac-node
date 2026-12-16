import Foundation
import Testing

@testable import MacRunCore

@Suite struct SourcePathResolutionTests {
    private func makeSandbox() throws -> (sandbox: URL, source: URL) {
        let sandbox = try makeTemporaryDirectory()
        let source = sandbox.appending(path: "src", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        return (sandbox, source)
    }

    private func makeDirectory(_ relativePath: String, in parent: URL) throws {
        try FileManager.default.createDirectory(
            at: parent.appending(path: relativePath), withIntermediateDirectories: true)
    }

    private func resolve(_ value: String, in source: URL) throws -> URL {
        try SourcePathResolution.resolve(value, within: source, option: "--subdir")
    }

    private func realPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    @Test func resolvesPlainSubdirectory() throws {
        let (sandbox, source) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try makeDirectory("apple", in: source)

        let resolved = try resolve("apple", in: source)

        #expect(realPath(resolved) == realPath(source.appending(path: "apple")))
    }

    @Test func resolvesNestedSubdirectory() throws {
        let (sandbox, source) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try makeDirectory("a/b", in: source)

        let resolved = try resolve("a/b", in: source)

        #expect(resolved.lastPathComponent == "b")
    }

    @Test func resolvesDotToSourceRoot() throws {
        let (sandbox, source) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let resolved = try resolve(".", in: source)

        #expect(realPath(resolved) == realPath(source))
    }

    @Test(arguments: ["", "/abs", "-x", "a/../b", "..", "a\nb", "a\rb", "a\0b"])
    func rejectsInvalidValue(_ value: String) throws {
        let (sandbox, source) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }

        #expect {
            try resolve(value, in: source)
        } throws: { error in
            if case SourcePathError.invalidValue = error { return true }
            return false
        }
    }

    @Test func reportsMissingPathAsNotFound() throws {
        let (sandbox, source) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }

        #expect(throws: SourcePathError.notFound(option: "--subdir", value: "missing")) {
            try resolve("missing", in: source)
        }
    }

    @Test func rejectsSymlinkPointingOutsideSource() throws {
        let (sandbox, source) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try makeDirectory("outside", in: sandbox)
        FileManager.default.createFile(
            atPath: sandbox.appending(path: "outside/file").path(percentEncoded: false), contents: Data())
        try FileManager.default.createSymbolicLink(
            at: source.appending(path: "link"), withDestinationURL: sandbox.appending(path: "outside"))

        #expect(throws: SourcePathError.escapesSource(option: "--subdir", value: "link")) {
            try resolve("link", in: source)
        }
        #expect(throws: SourcePathError.escapesSource(option: "--subdir", value: "link/file")) {
            try resolve("link/file", in: source)
        }
    }

    @Test func acceptsSymlinkPointingInsideSource() throws {
        let (sandbox, source) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try makeDirectory("real", in: source)
        try FileManager.default.createSymbolicLink(
            at: source.appending(path: "alias"), withDestinationURL: source.appending(path: "real"))

        let resolved = try resolve("alias", in: source)

        #expect(realPath(resolved) == realPath(source.appending(path: "real")))
    }

    @Test func doesNotTreatSiblingWithSharedNamePrefixAsInsideSource() throws {
        let (sandbox, source) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try makeDirectory("src-evil", in: sandbox)
        try FileManager.default.createSymbolicLink(
            at: source.appending(path: "sneaky"), withDestinationURL: sandbox.appending(path: "src-evil"))

        #expect(throws: SourcePathError.escapesSource(option: "--subdir", value: "sneaky")) {
            try resolve("sneaky", in: source)
        }
    }
}
