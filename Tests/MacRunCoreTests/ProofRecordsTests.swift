import Foundation
import Testing

@testable import MacRunCore

@Suite struct ProofRecordsTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "proofs-\(UUID().uuidString)")
    private let harness = FileManager.default.temporaryDirectory.appending(path: "harness-\(UUID().uuidString)")
    private let old = MacOSRelease(version: "27.2.1", build: "26B131")
    private let new = MacOSRelease(version: "27.3.0", build: "26C50")

    init() throws {
        try Data("harness".utf8).write(to: harness)
    }

    private func records(_ macOS: MacOSRelease) throws -> ProofRecords {
        try ProofRecords(directory: directory, harness: harness, macOS: macOS)
    }

    private func pass(_ macOS: MacOSRelease) throws -> ProofOutcome {
        try records(macOS).recordMenuProof(problem: nil)
        return try records(macOS).conclude()
    }

    @Test func markersAreForOneHarnessBuildAndOneMacOSBuild() throws {
        try records(old).recordWatchdogProof()
        try records(old).recordMenuProof(problem: nil)

        #expect(try records(old).isWatchdogProven)
        #expect(try records(old).menuProof == .passed)
        #expect(try !records(new).isWatchdogProven)
        #expect(try records(new).menuProof == nil)
        try Data("another harness".utf8).write(to: harness)
        #expect(try !records(old).isWatchdogProven)
        #expect(try records(old).menuProof == nil)
    }

    @Test func theFirstPassTellsNothing() throws {
        #expect(try pass(old) == ProofOutcome())
        #expect(ProofRecords.findLastPassedRelease(in: directory) == "27.2.1 (26B131)")
    }

    @Test func aMacOSChangeIsToldOnce() throws {
        _ = try pass(old)

        let outcome = try pass(new)

        #expect(outcome.note?.hasPrefix("macOS changed from 27.2.1 (26B131) to 27.3.0 (26C50). The checks") == true)
        #expect(!outcome.drawsMenuStandIns)
        #expect(try pass(new) == ProofOutcome())
    }

    @Test func failedMenusAreToldAtEveryStartAndDoNotCountAsAPass() throws {
        _ = try pass(old)
        try records(new).recordMenuProof(problem: "missing NSMenuTrackingSession.startMonitoringEvents:")

        for _ in 1...2 {
            let outcome = try records(new).conclude()
            #expect(outcome.drawsMenuStandIns)
            #expect(outcome.note?.contains("(missing NSMenuTrackingSession.startMonitoringEvents:). Tell the owner.") == true)
            #expect(outcome.note?.contains("docs/private-macos-parts.md") == true)
            #expect(outcome.note?.contains("macOS changed from 27.2.1") == true)
        }
        #expect(ProofRecords.findLastPassedRelease(in: directory) == "27.2.1 (26B131)")
    }

    @Test func aFailedProofNamesAMacOSChange() throws {
        #expect(try records(old).changeSinceLastPass == "")
        _ = try pass(old)
        #expect(try records(old).changeSinceLastPass == "")
        #expect(try records(new).changeSinceLastPass.contains("from 27.2.1 (26B131) to 27.3.0 (26C50)"))
    }
}
