import Foundation
import Testing

@testable import MacRunCore

@Suite struct DoctorParserTests {
    @Test func parsesIPv4AddressAndNoAddress() {
        #expect(DoctorProbe.parseIPv4Address("192.168.1.210\n") == "192.168.1.210")
        #expect(DoctorProbe.parseIPv4Address("\n") == nil)
    }

    @Test func parsesSpotlightIndexing() {
        let disabled = "/System/Volumes/Data/Volumes/Build:\n\tIndexing disabled.\n"
        #expect(DoctorProbe.parseSpotlightIndexing(disabled) == .disabled)
        #expect(DoctorProbe.parseSpotlightIndexing("/Volumes/Build:\n\tIndexing enabled. \n") == .enabled)
        #expect(DoctorProbe.parseSpotlightIndexing("mdutil: error") == nil)
    }

    @Test func parsesPmsetSettings() {
        let output = """
            System-wide power settings:
            Currently in use:
             standby              0
             sleep                0 (sleep prevented by powerd)
             displaysleep         10
             womp                 1
            """
        let settings = DoctorProbe.parsePmsetSettings(output)
        #expect(settings["sleep"] == 0)
        #expect(settings["displaysleep"] == 10)
        #expect(settings["Currently"] == nil)
    }

    @Test func parsesTheConsoleSessionAndItsLock() throws {
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict><key>IOConsoleUsers</key><array>
            <dict><key>kCGSSessionOnConsoleKey</key><false/><key>kCGSSessionUserNameKey</key><string>rhif</string></dict>
            <dict><key>CGSSessionScreenIsLocked</key><true/><key>kCGSSessionOnConsoleKey</key><true/>
            <key>kCGSSessionUserNameKey</key><string>builder</string></dict>
            </array></dict></plist>
            """
        let session = try DoctorProbe.parseConsoleSession(ioregPlist: Data(plist.utf8))
        #expect(session == ConsoleSession(userName: "builder", isScreenLocked: true))
    }

    @Test func treatsAMissingLockKeyAsUnlockedAndNobodyOnConsoleAsNil() throws {
        let unlocked = """
            <plist version="1.0"><dict><key>IOConsoleUsers</key><array>
            <dict><key>kCGSSessionOnConsoleKey</key><true/><key>kCGSSessionUserNameKey</key><string>builder</string></dict>
            </array></dict></plist>
            """
        #expect(try DoctorProbe.parseConsoleSession(ioregPlist: Data(unlocked.utf8))?.isScreenLocked == false)
        let nobody = "<plist version=\"1.0\"><dict><key>IOConsoleUsers</key><array/></dict></plist>"
        #expect(try DoctorProbe.parseConsoleSession(ioregPlist: Data(nobody.utf8)) == nil)
    }

    @Test func rejectsIoregOutputThatIsNotAPlist() {
        #expect(throws: DoctorProbeError.self) { try DoctorProbe.parseConsoleSession(ioregPlist: Data("oops".utf8)) }
    }

    @Test func parsesDisplayResolutions() throws {
        let json = """
            {"SPDisplaysDataType":[{"_name":"Apple M6","spdisplays_ndrvs":[
            {"_name":"Dummy","_spdisplays_resolution":"1920 x 1080 @ 60.00Hz","_spdisplays_pixels":"1920 x 1080"}]}]}
            """
        #expect(try DoctorProbe.parseDisplayResolutions(systemProfilerJSON: Data(json.utf8)) == ["1920 x 1080 @ 60.00Hz / 1920 x 1080"])
    }

    @Test func parsesNoDisplaysFromAnSSHSession() throws {
        let json = #"{"SPDisplaysDataType":[{"_name":"Apple M6","sppci_cores":"12"}]}"#
        #expect(try DoctorProbe.parseDisplayResolutions(systemProfilerJSON: Data(json.utf8)).isEmpty)
    }

    @Test func parsesAutomationMode() {
        let withoutAuthentication = """
            Automation Mode is disabled.
            This device DOES NOT REQUIRE user authentication to enable Automation Mode.
            """
        #expect(DoctorProbe.parseAutomationMode(withoutAuthentication) == .withoutAuthentication)
        #expect(DoctorProbe.parseAutomationMode("This device REQUIRES user authentication to enable Automation Mode.") == .requiresAuthentication)
        #expect(DoctorProbe.parseAutomationMode("???") == nil)
    }

    @Test func parsesHardwarePortsAndEtherAddress() {
        let ports = """

            Hardware Port: Ethernet
            Device: en0
            Ethernet Address: c8:80:6d:58:f6:93

            Hardware Port: Wi-Fi
            Device: en1
            Ethernet Address: c8:80:6d:50:ad:74

            VLAN Configurations
            ===================
            """
        #expect(DoctorProbe.parseHardwarePorts(ports).last == HardwarePort(name: "Wi-Fi", device: "en1", hardwareAddress: "c8:80:6d:50:ad:74"))
        #expect(DoctorProbe.parseHardwarePorts(ports).count == 2)
        #expect(DoctorProbe.parseEtherAddress("en1: flags=8863<UP>\n\tether c8:80:6d:50:ad:74\n\tinet 192.168.1.210") == "c8:80:6d:50:ad:74")
        #expect(DoctorProbe.parseEtherAddress("lo0: flags=8049<UP>") == nil)
    }

    @Test func parsesIOSRuntimeMajorVersionsFromBundleNames() {
        #expect(DoctorProbe.parseIOSRuntimeMajorVersion(bundleName: "iOS 27.2.simruntime") == 27)
        #expect(DoctorProbe.parseIOSRuntimeMajorVersion(bundleName: "iOS 18.simruntime") == 18)
        #expect(DoctorProbe.parseIOSRuntimeMajorVersion(bundleName: "tvOS 27.2.simruntime") == nil)
        #expect(DoctorProbe.parseIOSRuntimeMajorVersion(bundleName: "iOS 27.2") == nil)
    }

    @Test func parsesDeviceNameFromDevicePlist() {
        let plist = "<plist version=\"1.0\"><dict><key>name</key><string>mac-node golden iPhone 17</string></dict></plist>"
        #expect(DoctorProbe.parseDeviceName(devicePlist: Data(plist.utf8)) == "mac-node golden iPhone 17")
        #expect(DoctorProbe.parseDeviceName(devicePlist: Data("junk".utf8)) == nil)
    }

    @Test func readsDeviceNamesThroughTheResolvedDeviceSetLink() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "doctor-device-set-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let deviceSet = folder.appending(path: "Devices")
        let deviceFolder = deviceSet.appending(path: "ABC-123")
        try FileManager.default.createDirectory(at: deviceFolder, withIntermediateDirectories: true)
        let plist = "<plist version=\"1.0\"><dict><key>name</key><string>mac-node golden iPhone 17</string></dict></plist>"
        try Data(plist.utf8).write(to: deviceFolder.appending(path: "device.plist"))
        let link = folder.appending(path: "Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: deviceSet)

        let resolvedPath = DoctorProbe.resolveSymlinks(link.path)

        let names = try DoctorProbe.readDeviceNames(inDeviceSet: URL(filePath: resolvedPath, directoryHint: .isDirectory))
        #expect(names == ["mac-node golden iPhone 17"])
    }

    @Test func parsesMacUIPermissions() throws {
        let output = #"{"accessibility":true,"responsibility":"disclaimed","screen_recording":false}"#
        #expect(try DoctorProbe.parseMacUIPermissions(output) == MacUIPermissions(accessibility: true, screenRecording: false, responsibility: "disclaimed"))
        #expect(throws: DoctorProbeError.self) { try DoctorProbe.parseMacUIPermissions("not json") }
    }

    @Test func findsTheWholeDiskOfAMountDevice() {
        #expect(DoctorProbe.wholeDiskDevice(ofMountDevice: "/dev/disk5s1") == "/dev/disk5")
        #expect(DoctorProbe.wholeDiskDevice(ofMountDevice: "/dev/disk12s3s1") == "/dev/disk12")
        #expect(DoctorProbe.wholeDiskDevice(ofMountDevice: "//user@host/share") == nil)
    }

    @Test func parsesNVMeAndSATATemperatures() {
        let nvme = "Critical Warning:                   0x00\nTemperature:                        37 Celsius\nAvailable Spare:   100%\n"
        #expect(DoctorProbe.parseSmartctlTemperatureCelsius(nvme) == 37)
        let sata = "194 Temperature_Celsius     0x0022   066   049   000    Old_age   Always       -       34 (Min/Max 20/49)\n"
        #expect(DoctorProbe.parseSmartctlTemperatureCelsius(sata) == 34)
        #expect(DoctorProbe.parseSmartctlTemperatureCelsius("Smartctl open device: failed") == nil)
    }

    @Test func findsTheNewestFinishedNightlyCleanup() throws {
        let log = """
            2026-12-12T03:00:00Z gc finished schedule=nightly dry_run=false deleted=2 skipped=0 freed_bytes=10
            2026-12-13T03:00:05Z gc finished schedule=nightly dry_run=false deleted=0 skipped=0 freed_bytes=0
            2026-12-13T09:00:00Z gc finished schedule=regular dry_run=false deleted=1 skipped=0 freed_bytes=5
            2026-12-14T03:00:00Z gc finished schedule=nightly dry_run=true deleted=0 skipped=0 freed_bytes=0
            """
        let expected = try #require(ISO8601DateFormatter().date(from: "2026-12-13T03:00:05Z"))
        #expect(DoctorProbe.parseLastNightlyCleanup(gcLog: log) == expected)
        #expect(DoctorProbe.parseLastNightlyCleanup(gcLog: "") == nil)
    }

    @Test func readsAuthorizedKeyOptionsWithoutTheKey() {
        let line = #"command="/usr/local/bin/mac-node-dispatch",from="192.168.1.172",restrict ssh-ed25519 AAAASECRET"#
        #expect(DoctorProbe.authorizedKeyOptions(of: line) == #"command="/usr/local/bin/mac-node-dispatch",from="192.168.1.172",restrict"#)
    }

    @Test func treatsOwnershipFlagAsIgnoredOnlyWhenSet() {
        let ignored = MountFacts(mountPoint: "/Volumes/Build", device: "/dev/disk5s1", flags: UInt32(MNT_IGNORE_OWNERSHIP))
        let owned = MountFacts(mountPoint: "/Volumes/Build", device: "/dev/disk5s1", flags: UInt32(MNT_LOCAL))
        #expect(ignored.isOwnershipIgnored)
        #expect(!owned.isOwnershipIgnored)
    }
}

@Suite struct DoctorEvaluationTests {
    @Test func warnsAboutAMacOSChangeAndFailedMenus() {
        func evaluate(_ lastPassed: String?, _ menuProof: ProofRecords.MenuProof?) -> [DoctorProblem] {
            DoctorEvaluation.evaluateMacOSProofs(current: "27.3 (B)", lastPassed: lastPassed, menuProof: menuProof)
        }
        #expect(evaluate(nil, nil).isEmpty)
        #expect(evaluate("27.3 (B)", .passed).isEmpty)
        #expect(evaluate("27.2 (A)", .passed).map(\.status) == [.warn])
        // A failed check is not run again, so nothing says that a new start would.
        let failed = evaluate("27.2 (A)", .failed("missing x"))
        #expect(failed.map(\.status) == [.warn])
        #expect(details(failed).contains("missing x; the checks last passed on 27.2 (A)"))
        #expect(!failed.contains { $0.fix.contains("Start a live session") })
    }

    private func details(_ problems: [DoctorProblem]) -> String { problems.map(\.detail).joined(separator: "; ") }

    @Test func buildsAPassingCheckWithEmptyFix() {
        let check = DoctorCheck(name: "x", passDetail: "fine", problems: [])
        #expect(check == DoctorCheck(name: "x", status: .pass, detail: "fine", fix: ""))
    }

    @Test func aFailingProblemOutranksWarningsAndJoinsDetailsAndFixes() {
        let check = DoctorCheck(
            name: "x", passDetail: "fine",
            problems: [.warn("a", fix: "fix a"), .fail("b", fix: ""), .fail("c", fix: "fix c")])
        #expect(check == DoctorCheck(name: "x", status: .fail, detail: "a; b; c", fix: "fix a fix c"))
        #expect(DoctorCheck(name: "x", passDetail: "", problems: [.warn("a", fix: "f")]).status == .warn)
    }

    @Test func encodesTheReportAsDoctorJSON() throws {
        let report = DoctorReport(checks: [.skipped(name: "ssd-temperature", detail: "no smartctl")])
        let json = try #require(String(data: JSONEncoder().encode(report), encoding: .utf8))
        #expect(json.contains(#""status":"skip""#))
        #expect(json.contains(#""checks":[{"#))
    }

    @Test func macIPPassesOnAnyInterfaceWithTheExpectedAddress() {
        #expect(DoctorEvaluation.evaluateMacIP(addresses: [("en0", nil), ("en1", "192.168.1.210")]).isEmpty)
        let problems = DoctorEvaluation.evaluateMacIP(addresses: [("en0", "192.168.1.209")])
        #expect(problems.first?.status == .fail)
        #expect(details(problems).contains("en0: 192.168.1.209"))
    }

    @Test func buildVolumeReportsEveryProblem() {
        let good = MountFacts(mountPoint: "/Volumes/Build", device: "/dev/disk5s1", flags: 0)
        #expect(DoctorEvaluation.evaluateBuildVolume(mount: good, probeFailure: nil, spotlight: .disabled).isEmpty)
        let bad = MountFacts(mountPoint: "/", device: "/dev/disk3s1", flags: UInt32(MNT_IGNORE_OWNERSHIP))
        let problems = DoctorEvaluation.evaluateBuildVolume(mount: bad, probeFailure: "cannot create x", spotlight: .enabled)
        #expect(problems.count == 4)
        #expect(problems.contains { $0.fix.contains("diskutil enableOwnership") })
        #expect(problems.contains { $0.fix.contains("mdutil -i off") })
    }

    @Test func foldersMustExistAndBeOwnedByTheCurrentUser() {
        let entries: [(path: String, facts: FileFacts?)] = [
            ("/r/jobs", FileFacts(path: "/r/jobs", ownerID: 502, permissions: 0o755)),
            ("/r/locks", FileFacts(path: "/r/locks", ownerID: 0, permissions: 0o755)),
            ("/r/ci", nil),
        ]
        let problems = DoctorEvaluation.evaluateOwnedFolders(entries, currentUserID: 502)
        #expect(problems.count == 2)
        #expect(problems.allSatisfy { $0.fix == "Run 'sudo install/mac.sh' from the admin clone." })
    }

    @Test func consoleMustBelongToTheCurrentUser() {
        #expect(DoctorEvaluation.evaluateConsoleOwner("builder", expected: "builder").isEmpty)
        #expect(DoctorEvaluation.evaluateConsoleOwner("rhif", expected: "builder").first?.status == .fail)
    }

    @Test func screenAwakeNeedsAnUnlockedConsoleAndNoSleep() {
        let unlocked = ConsoleSession(userName: "builder", isScreenLocked: false)
        #expect(DoctorEvaluation.evaluateScreenAwake(consoleSession: unlocked, powerSettings: ["sleep": 0, "displaysleep": 0]).isEmpty)
        let locked = ConsoleSession(userName: "builder", isScreenLocked: true)
        #expect(DoctorEvaluation.evaluateScreenAwake(consoleSession: locked, powerSettings: ["sleep": 0, "displaysleep": 10]).count == 2)
        #expect(DoctorEvaluation.evaluateScreenAwake(consoleSession: nil, powerSettings: ["sleep": 0, "displaysleep": 0]).count == 1)
        #expect(DoctorEvaluation.evaluateScreenAwake(consoleSession: unlocked, powerSettings: [:]).allSatisfy { $0.status == .warn })
    }

    @Test func displayWarnsWhenNoneIsVisibleAndFailsOnTheWrongResolution() {
        #expect(DoctorEvaluation.evaluateDisplays(resolutions: ["1920 x 1080 @ 60.00Hz"]).isEmpty)
        #expect(DoctorEvaluation.evaluateDisplays(resolutions: []).first?.status == .warn)
        #expect(DoctorEvaluation.evaluateDisplays(resolutions: ["1024 x 768"]).first?.status == .fail)
    }

    @Test func automationModeMustNotNeedAuthentication() {
        #expect(DoctorEvaluation.evaluateAutomationMode(.withoutAuthentication).isEmpty)
        #expect(DoctorEvaluation.evaluateAutomationMode(.requiresAuthentication).first?.status == .fail)
        #expect(DoctorEvaluation.evaluateAutomationMode(nil).first?.status == .warn)
    }

    @Test func wifiWarnsBelowMinus65AndFailsOnPrivateAddress() {
        let strong = WifiStatus(rssiDbm: -55, noiseDbm: -90, transmitRateMbps: 866)
        let weak = WifiStatus(rssiDbm: -70, noiseDbm: -90, transmitRateMbps: 100)
        #expect(DoctorEvaluation.evaluateWifi(status: strong, hardwareAddress: "C8:80:6D:50:AD:74", currentAddress: "c8:80:6d:50:ad:74").isEmpty)
        #expect(DoctorEvaluation.evaluateWifi(status: weak, hardwareAddress: "a", currentAddress: "a").first?.status == .warn)
        #expect(DoctorEvaluation.evaluateWifi(status: strong, hardwareAddress: "a", currentAddress: "b").first?.status == .fail)
        #expect(DoctorEvaluation.evaluateWifi(status: strong, hardwareAddress: nil, currentAddress: nil).first?.status == .warn)
        #expect(DoctorEvaluation.evaluateWifi(status: nil, hardwareAddress: "a", currentAddress: "a").first?.status == .warn)
        #expect(
            DoctorEvaluation.evaluateWifi(
                status: strong, hardwareAddress: "c8:80:6d:50:ad:74", currentAddress: "02:00:00:00:00:00"
            ).map(\.status) == [.warn])
    }

    @Test func xcodeMustBeAnAppAndLicensed() {
        let path = "/Applications/Xcode.app/Contents/Developer"
        #expect(DoctorEvaluation.evaluateXcode(selectedPath: path, licenseCheckExitStatus: 0).isEmpty)
        #expect(DoctorEvaluation.evaluateXcode(selectedPath: "/Applications/Xcode-beta.app/Contents/Developer", licenseCheckExitStatus: 0).isEmpty)
        #expect(DoctorEvaluation.evaluateXcode(selectedPath: "/Library/Developer/CommandLineTools", licenseCheckExitStatus: 69).count == 2)
    }

    @Test func iosRuntimeMustBe26OrNewer() {
        #expect(DoctorEvaluation.evaluateIOSRuntimes(majorVersions: [18, 27]).isEmpty)
        #expect(DoctorEvaluation.evaluateIOSRuntimes(majorVersions: [18]).first?.status == .fail)
        #expect(DoctorEvaluation.evaluateIOSRuntimes(majorVersions: []).first?.status == .fail)
    }

    @Test func simulatorsNeedTheRelocatedSetAndBothGoldens() {
        let goldens = ["mac-node golden iPhone 17", "mac-node golden iPad (A16)"]
        let set = "/Volumes/Build/sims/Devices"
        #expect(DoctorEvaluation.evaluateSimulators(resolvedDeviceSet: set, isDeviceSetSymlink: true, deviceNames: goldens, goldenNames: goldens).isEmpty)
        let notMoved = DoctorEvaluation.evaluateSimulators(resolvedDeviceSet: "/Users/builder/Library/Developer/CoreSimulator/Devices", isDeviceSetSymlink: false, deviceNames: [goldens[0]], goldenNames: goldens)
        #expect(notMoved.count == 2)
        #expect(details(notMoved).contains("mac-node golden iPad (A16)"))
    }

    @Test func installedLinksMustResolveIntoLibexec() {
        let libexec = "/usr/local/libexec/mac-node"
        let tools = [("/usr/local/bin/mac-run", libexec + "/mac-run"), ("/usr/local/bin/macui", "/tmp/macui")]
        #expect(DoctorEvaluation.evaluateInstalledLinks(tools, libexecPath: libexec).count == 1)
    }

    @Test func installedFilesMustBeRootOwnedAndNotWritableByOthers() {
        func facts(_ path: String, owner: UInt32, mode: Int) -> (path: String, facts: FileFacts?) {
            (path, FileFacts(path: path, ownerID: owner, permissions: mode))
        }
        let problems = DoctorEvaluation.evaluateRootOwnership([
            facts("/a", owner: 0, mode: 0o755), facts("/b", owner: 502, mode: 0o755),
            facts("/c", owner: 0, mode: 0o775), facts("/d", owner: 0, mode: 0o757), ("/e", nil),
        ])
        #expect(problems.count == 4)
    }

    @Test func theXCTestDriverFilesMustBeRootOwnedAndAMissingOneNamesMakeDistAndTheInstaller() {
        let runner = "/usr/local/libexec/mac-node/xcdriver/Release/MacNodeXCDriverUITests-Runner.app"
        let problems = DoctorEvaluation.evaluateRootOwnership(
            [
                ("/usr/local/libexec/mac-node/xcdriver", FileFacts(path: "", ownerID: 0, permissions: 0o755)),
                ("/usr/local/libexec/mac-node/xcdriver/MacNodeXCDriver.xctestrun", nil),
                (runner, FileFacts(path: runner, ownerID: 502, permissions: 0o755)),
            ], fix: DoctorEvaluation.xcdriverInstallFix)

        #expect(problems.map(\.status) == [.fail, .fail])
        #expect(problems.map(\.fix) == [DoctorEvaluation.xcdriverInstallFix, DoctorEvaluation.xcdriverInstallFix])
    }

    @Test func axeVersionMustNameThePin() {
        #expect(DoctorEvaluation.evaluateAXeVersion("axe \(AXePin.version)").isEmpty)
        #expect(DoctorEvaluation.evaluateAXeVersion("axe 0.0.1").count == 1)
    }

    private static let adHocCodesignOutput = """
        Executable=/Users/builder/mac-node-dev/wet-hyena/.build/out/Products/Release/macui
        Identifier=macui
        Format=Mach-O thin (arm64)
        CodeDirectory v=20400 size=3902 flags=0x20002(adhoc,linker-signed) hashes=119+0 location=embedded
        Signature=adhoc
        Info.plist=not bound
        TeamIdentifier=not set
        Sealed Resources=none
        Internal requirements=none
        """

    private static let developerIDCodesignOutput = """
        Executable=/usr/local/libexec/mac-node/macui
        Identifier=com.mac-node.macui
        Format=Mach-O thin (arm64)
        CodeDirectory v=20500 size=4012 flags=0x0(none) hashes=119+7 location=embedded
        Signature size=8994
        Authority=Developer ID Application: Example Owner (ABCDE12345)
        Authority=Developer ID Certification Authority
        Authority=Apple Root CA
        Timestamp=Dec 15, 2026 at 16:30:00
        Info.plist=not bound
        TeamIdentifier=ABCDE12345
        Sealed Resources=none
        Internal requirements count=1 size=172
        """

    @Test func parsesAdHocSignature() throws {
        #expect(try DoctorProbe.parseMacUISignature(Self.adHocCodesignOutput) == .adHoc)
    }

    @Test func parsesDeveloperIDSignatureWithItsLeafAuthorityAndTeam() throws {
        #expect(
            try DoctorProbe.parseMacUISignature(Self.developerIDCodesignOutput)
                == .identity(authority: "Developer ID Application: Example Owner (ABCDE12345)", teamIdentifier: "ABCDE12345"))
    }

    @Test func parsesSignatureWithoutTeam() throws {
        let output = "Identifier=x\nAuthority=Some Local Certificate\nTeamIdentifier=not set\n"
        #expect(try DoctorProbe.parseMacUISignature(output) == .identity(authority: "Some Local Certificate", teamIdentifier: nil))
    }

    @Test func rejectsCodesignOutputOfUnsignedBinary() {
        #expect(throws: DoctorProbeError.self) { try DoctorProbe.parseMacUISignature("Identifier=macui\nSignature=none\n") }
    }

    @Test func adHocSignatureWarnsThatGrantsAreLostOnEveryInstall() {
        let problems = DoctorEvaluation.evaluateMacUISignature(.adHoc)
        #expect(problems.map(\.status) == [.warn])
        #expect(problems.first?.fix.contains("after every install") == true)
        #expect(DoctorEvaluation.evaluateMacUISignature(.identity(authority: "A", teamIdentifier: "T")).isEmpty)
    }

    @Test func describesSignatureForThePassDetail() {
        #expect(DoctorEvaluation.describeMacUISignature(.adHoc) == "signed ad hoc")
        #expect(
            DoctorEvaluation.describeMacUISignature(.identity(authority: "Developer ID Application: Example Owner (ABCDE12345)", teamIdentifier: "ABCDE12345"))
                == "signed by Developer ID Application: Example Owner (ABCDE12345), team ABCDE12345")
    }

    private static let macuiPath = "/Users/builder/mac-node-dev/wet-hyena/.build/out/Products/Release/macui"

    @Test func parsesTCCRowsOfTheGivenClientOnly() {
        let output = [
            "kTCCServiceSystemPolicyAllFiles\t\(Self.macuiPath)\t2\t2026-12-15 16:18:50",
            "kTCCServiceScreenCapture\t\(Self.macuiPath)\t2\t2026-12-16 09:00:00",
            "kTCCServiceAccessibility\t/usr/local/libexec/mac-node/macui\t2\t2026-12-15 16:18:50",
            "kTCCServiceAccessibility\t\(Self.macuiPath)\t0\t2026-12-15 16:18:50",
            "garbled line",
        ].joined(separator: "\n")

        let entries = DoctorProbe.parseTCCEntries(sqliteOutput: output, client: Self.macuiPath)

        #expect(entries == [
            TCCEntry(service: "kTCCServiceSystemPolicyAllFiles", authValue: 2, lastModified: "2026-12-15 16:18:50"),
            TCCEntry(service: "kTCCServiceScreenCapture", authValue: 2, lastModified: "2026-12-16 09:00:00"),
            TCCEntry(service: "kTCCServiceAccessibility", authValue: 0, lastModified: "2026-12-15 16:18:50"),
        ])
        #expect(DoctorProbe.parseTCCEntries(sqliteOutput: "", client: Self.macuiPath).isEmpty)
    }

    @Test func fileAccessRequestWarnsWithTheDateAndTheInternalDiskAdvice() {
        let request = TCCEntry(service: "kTCCServiceSystemPolicyAllFiles", authValue: 0, lastModified: "2026-12-15 16:18:50")

        let problems = DoctorEvaluation.evaluateFileAccessRequests([request])

        #expect(problems.map(\.status) == [.warn])
        #expect(
            problems.first?.detail
                == "macui asked for file access (kTCCServiceSystemPolicyAllFiles, 2026-12-15 16:18:50): something handed it a path on /Volumes/Build. mac-node keeps macui's files on the internal disk; if a dialog for macui is on screen, either answer is fine.")
        #expect(DoctorEvaluation.evaluateFileAccessRequests([]).isEmpty)
    }

    // The structure of builder's file as recorded on the Mac with `plutil -p`.
    private static let screenCaptureApprovals = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>\(macuiPath)</key>
            <dict>
                <key>kScreenCaptureAlertableUsageCount</key>
                <integer>48</integer>
                <key>kScreenCaptureApprovalLastAlerted</key>
                <date>2026-12-15T16:27:29Z</date>
                <key>kScreenCaptureApprovalLastUsed</key>
                <date>2026-12-15T20:19:34Z</date>
                <key>kScreenCapturePrivacyHintDate</key>
                <date>2027-01-14T16:27:29Z</date>
                <key>kScreenCapturePrivacyHintPolicy</key>
                <integer>2592000</integer>
            </dict>
        </dict>
        </plist>
        """

    @Test func parsesTheScreenCaptureApprovalOfTheGivenExecutableOnly() throws {
        let data = Data(Self.screenCaptureApprovals.utf8)

        let approval = try DoctorProbe.parseScreenCaptureApproval(propertyList: data, executablePath: Self.macuiPath)

        #expect(approval == ScreenCaptureApproval(privacyHintDate: ISO8601DateFormatter().date(from: "2027-01-14T16:27:29Z")))
        #expect(try DoctorProbe.parseScreenCaptureApproval(propertyList: data, executablePath: "/usr/local/libexec/mac-node/macui") == nil)
        #expect(throws: (any Error).self) {
            try DoctorProbe.parseScreenCaptureApproval(propertyList: Data("not a plist".utf8), executablePath: Self.macuiPath)
        }
    }

    @Test func warnsThatMacOSWillAskOnceWhenMacuiHasNoApproval() {
        let problems = DoctorEvaluation.evaluateScreenCaptureApproval(nil, now: Date())

        #expect(problems.map(\.status) == [.warn])
        #expect(problems.first?.detail == "macOS will ask once to let macui capture the screen without the picker; at its first capture someone at the Mac must answer Allow")
    }

    @Test func warnsThatMacOSWillAskAgainWhenThePrivacyHintDateHasPassed() {
        let hintDate = ISO8601DateFormatter().date(from: "2027-01-14T16:27:29Z")!
        let approval = ScreenCaptureApproval(privacyHintDate: hintDate)

        let problems = DoctorEvaluation.evaluateScreenCaptureApproval(approval, now: hintDate.addingTimeInterval(1))

        #expect(problems.map(\.status) == [.warn])
        #expect(problems.first?.detail == "macOS will show macui's screen-capture alert again at its next capture; answer Allow at the Mac")
    }

    @Test func passesAndNamesTheNextReminderWhileThePrivacyHintDateIsAhead() {
        let hintDate = ISO8601DateFormatter().date(from: "2027-01-14T16:27:29Z")!
        let approval = ScreenCaptureApproval(privacyHintDate: hintDate)

        #expect(DoctorEvaluation.evaluateScreenCaptureApproval(approval, now: hintDate.addingTimeInterval(-1)).isEmpty)
        #expect(DoctorEvaluation.describeNextScreenCaptureReminder(approval) == "; next screen-capture reminder 2027-01-14")
        #expect(DoctorEvaluation.describeNextScreenCaptureReminder(nil).isEmpty)
    }

    @Test func rrsyncMustUseHomebrewRsync() {
        #expect(DoctorEvaluation.evaluateRrsync(source: "import os\nRSYNC = '/opt/homebrew/bin/rsync'\n").isEmpty)
        #expect(DoctorEvaluation.evaluateRrsync(source: "RSYNC = '/usr/bin/rsync'\n").count == 1)
    }

    private func evaluatePermissions(
        accessibility: Bool, screenRecording: Bool, responsibility: String = "disclaimed", tccEntries: [TCCEntry] = []
    ) -> [DoctorProblem] {
        DoctorEvaluation.evaluateMacUIPermissions(
            MacUIPermissions(accessibility: accessibility, screenRecording: screenRecording, responsibility: responsibility),
            macui: Self.macuiPath, tccEntries: tccEntries)
    }

    @Test func macuiPermissionsNeedBothGrantsAndDisclaim() {
        #expect(evaluatePermissions(accessibility: true, screenRecording: true).isEmpty)
        let none = evaluatePermissions(accessibility: false, screenRecording: false, responsibility: "inherited")
        #expect(none.map(\.status) == [.warn, .warn, .warn])
    }

    @Test func missingGrantsOnlyWarnAndSayTheDefaultDriverNeedsNone() {
        let check = DoctorCheck(
            name: "macui-permissions", passDetail: "",
            problems: evaluatePermissions(accessibility: false, screenRecording: false))

        #expect(check.status == .warn)
        #expect(check.detail.contains("only for sessions started with driver macui"))
        #expect(check.detail.contains("the default XCTest driver needs none"))
    }

    @Test func missingGrantsFixIsTheOwnerStepWithTheCheckedPath() {
        let problems = evaluatePermissions(accessibility: false, screenRecording: true)

        #expect(problems.map(\.detail) == ["macui has no Accessibility permission; \(DoctorEvaluation.macuiOptionalNote)"])
        #expect(problems.first?.fix == MacUIGrants.ownerStep(macui: Self.macuiPath))
        #expect(problems.first?.fix.contains("remove the old macui entry first") == true)
        #expect(problems.first?.fix.contains("then add \(Self.macuiPath) again") == true)
    }

    @Test func aListedButUngrantedEntryIsReportedAsBelongingToAnEarlierBuild() {
        let rows = [
            "kTCCServiceScreenCapture\t\(Self.macuiPath)\t2\t2026-12-15 16:18:50",
            "kTCCServiceAccessibility\t\(Self.macuiPath)\t0\t2026-12-15 16:18:50",
        ].joined(separator: "\n")
        let entries = DoctorProbe.parseTCCEntries(sqliteOutput: rows, client: Self.macuiPath)

        let problems = evaluatePermissions(accessibility: false, screenRecording: false, tccEntries: entries)

        #expect(problems.map(\.detail) == [
            "macui has no Accessibility permission; \(DoctorEvaluation.macuiOptionalNote)",
            "System Settings lists macui for Screen Recording, but the entry belongs to an earlier build: remove it, then add \(Self.macuiPath) again.",
        ])
    }

    private static let xcodeAppPath = "/Applications/Xcode.app"

    @Test func xcodeDiskAccessPassesWithAnAllowedAllFilesRowForTheBundleID() {
        let rows = [
            "kTCCServiceSystemPolicyAllFiles\tcom.apple.dt.Xcode\t2\t2026-12-16 10:00:00",
            "kTCCServiceSystemPolicyAllFiles\tcom.apple.Terminal\t0\t2026-12-16 10:00:00",
        ].joined(separator: "\n")
        let entries = DoctorProbe.parseTCCEntries(sqliteOutput: rows, clients: [DoctorProbe.xcodeBundleID, Self.xcodeAppPath])

        #expect(DoctorEvaluation.evaluateXcodeDiskAccess(entries).isEmpty)
    }

    @Test func xcodeDiskAccessPassesWithAnAllowedRowForTheAppPath() {
        let rows = "kTCCServiceSystemPolicyAllFiles\t\(Self.xcodeAppPath)\t2\t2026-12-16 10:00:00"
        let entries = DoctorProbe.parseTCCEntries(sqliteOutput: rows, clients: [DoctorProbe.xcodeBundleID, Self.xcodeAppPath])

        #expect(DoctorEvaluation.evaluateXcodeDiskAccess(entries).isEmpty)
    }

    @Test func xcodeDiskAccessWarnsWithTheOwnerStepWhenThereIsNoAllowedRow() {
        let rows = [
            "kTCCServiceSystemPolicyAllFiles\tcom.apple.dt.Xcode\t0\t2026-12-16 10:00:00",
            "kTCCServiceScreenCapture\tcom.apple.dt.Xcode\t2\t2026-12-16 10:00:00",
            "kTCCServiceSystemPolicyAllFiles\tcom.apple.Terminal\t2\t2026-12-16 10:00:00",
        ].joined(separator: "\n")
        let entries = DoctorProbe.parseTCCEntries(sqliteOutput: rows, clients: [DoctorProbe.xcodeBundleID, Self.xcodeAppPath])

        let problems = DoctorEvaluation.evaluateXcodeDiskAccess(entries)

        #expect(problems.map(\.status) == [.warn])
        #expect(problems.first?.fix == "System Settings › Privacy & Security › Full Disk Access: add /Applications/Xcode.app and switch it on; without it macOS package and unit tests can stop at a removable-volume prompt")
        #expect(DoctorEvaluation.evaluateXcodeDiskAccess([]).map(\.status) == [.warn])
    }

    @Test func findsTheXcodeAppInsideTheSelectedDeveloperPath() {
        #expect(DoctorEvaluation.xcodeAppPath(inSelectedPath: "/Applications/Xcode.app/Contents/Developer") == Self.xcodeAppPath)
        #expect(DoctorEvaluation.xcodeAppPath(inSelectedPath: "/Applications/Xcode-beta.app") == "/Applications/Xcode-beta.app")
        #expect(DoctorEvaluation.xcodeAppPath(inSelectedPath: "/Library/Developer/CommandLineTools") == nil)
    }

    @Test func authorizedKeyMustBeForcedAndRestricted() {
        let good = #"command="/usr/local/bin/mac-node-dispatch",from="192.168.1.172",restrict ssh-ed25519 AAAASECRET"#
        #expect(DoctorEvaluation.evaluateAuthorizedKeys(lines: ["ssh-rsa other", good], isEditableByBuilder: true).isEmpty)
        let unforced = #"from="192.168.1.172",restrict ssh-ed25519 AAAASECRET"#
        let problems = DoctorEvaluation.evaluateAuthorizedKeys(lines: [unforced], isEditableByBuilder: true)
        #expect(problems.first?.status == .fail)
        #expect(problems.last?.detail == DoctorEvaluation.authorizedKeysEditableNote)
        #expect(!details(problems).contains("AAAASECRET"))
        #expect(DoctorEvaluation.evaluateAuthorizedKeys(lines: [], isEditableByBuilder: true).first?.status == .fail)
        let unrestricted = #"command="/usr/local/bin/mac-node-dispatch",from="192.168.1.172" ssh-ed25519 AAAASECRET"#
        #expect(DoctorEvaluation.evaluateAuthorizedKeys(lines: [unrestricted], isEditableByBuilder: true).first?.detail.contains("restrict") == true)
    }

    @Test func aRootOwnedKeysFileHoldingTheForcedLineNeedsNoEditableNote() {
        let good = #"command="/usr/local/bin/mac-node-dispatch",from="192.168.1.172",restrict ssh-ed25519 AAAASECRET"#
        #expect(DoctorEvaluation.evaluateAuthorizedKeys(lines: [good], isEditableByBuilder: false).isEmpty)
        let detail = DoctorEvaluation.describeForcedKey(in: "/etc/ssh/authorized_keys/builder", isEditableByBuilder: false)
        #expect(detail.contains("/etc/ssh/authorized_keys/builder"))
        #expect(!detail.contains("builder can edit"))
        let problems = DoctorEvaluation.evaluateAuthorizedKeys(lines: ["ssh-rsa other"], isEditableByBuilder: false)
        #expect(problems.map(\.status) == [.fail])
    }

    @Test func anUndeterminedKeysFileWarnsAndNamesWhatBlockedIt() {
        let problems = DoctorEvaluation.evaluateUndeterminedKeysFile(reason: "cannot read /etc/ssh/sshd_config")

        #expect(problems.map(\.status) == [.warn])
        #expect(details(problems) == "cannot tell which file sshd reads for builder's keys: cannot read /etc/ssh/sshd_config")
    }

    @Test func ssdTemperatureWarnsFrom70() {
        func evaluate(_ celsius: Int?) -> [DoctorProblem] {
            DoctorEvaluation.evaluateSSDTemperature(celsius: celsius, smartctlExitStatus: 0, disk: "/dev/disk5", smartctlMessage: "")
        }
        #expect(evaluate(69).isEmpty)
        #expect(evaluate(70).first?.status == .warn)
        #expect(evaluate(nil).first?.status == .warn)
    }

    @Test func memoryPressureWarnsOnWarningAndCritical() {
        #expect(DoctorEvaluation.evaluateMemoryPressure(.normal).isEmpty)
        #expect(DoctorEvaluation.evaluateMemoryPressure(.warning).first?.fix == "Drop to one simulator slot.")
        #expect(DoctorEvaluation.evaluateMemoryPressure(.critical).first?.status == .warn)
        #expect(DoctorEvaluation.evaluateMemoryPressure(nil).first?.status == .warn)
    }

    @Test func freeDiskWarnsBelow150GB() {
        #expect(DoctorEvaluation.evaluateFreeDisk(freeBytes: 150_000_000_000).isEmpty)
        #expect(DoctorEvaluation.evaluateFreeDisk(freeBytes: 149_999_999_999).first?.status == .warn)
    }

    @Test func internalDiskWarnsBelowTheStagingFloorAndNamesTheFix() {
        let floor = TestStagePlanner.minimumFreeBytesAfterStaging
        #expect(DoctorEvaluation.evaluateInternalDisk(freeBytes: floor, stageBytes: 0).isEmpty)

        let problem = DoctorEvaluation.evaluateInternalDisk(freeBytes: floor - 1, stageBytes: 700_000_000).first
        #expect(problem?.status == .warn)
        #expect(problem?.fix.contains("mac-test gc") == true)
    }

    @Test func lastCleanupWarnsAfter26HoursOrWhenMissing() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(DoctorEvaluation.evaluateLastCleanup(lastNightlyRun: now.addingTimeInterval(-25 * 3600), now: now).isEmpty)
        #expect(DoctorEvaluation.evaluateLastCleanup(lastNightlyRun: now.addingTimeInterval(-27 * 3600), now: now).first?.status == .warn)
        #expect(DoctorEvaluation.evaluateLastCleanup(lastNightlyRun: nil, now: now).first?.status == .warn)
    }

    @Test func drainWarnsWhileTheFlagExists() {
        #expect(DoctorEvaluation.evaluateDrain(isDraining: false).isEmpty)
        #expect(DoctorEvaluation.evaluateDrain(isDraining: true).first?.fix == "Run 'mac-test drain --resume'.")
    }
}

@Suite struct DoctorRunTests {
    @Test func reportsEveryCheckInOrderWithoutCrashingOnAnEmptyHome() throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: "doctor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }

        let report = Doctor(
            paths: makeTestPaths(root: temporary), homeDirectory: temporary,
            sshdConfigPath: temporary.appending(path: "no-sshd_config").path
        ).run()

        #expect(report.checks.map(\.name) == [
            "mac-ip", "build-volume", "folders", "console-user", "screen-awake", "display", "automation-mode",
            "wifi", "xcode", "ios-runtime", "simulators", "installed-tools", "xcdriver", "macui-permissions",
            "xcode-disk-access", "authorized-key", "ssd-temperature", "macos-proofs", "memory-pressure", "free-disk", "internal-disk", "desktop", "last-cleanup", "drain",
        ])
        #expect(report.checks.filter { $0.status == .pass }.allSatisfy { $0.fix.isEmpty })
        #expect(report.checks.first { $0.name == "authorized-key" }?.status == .warn)
    }
}
