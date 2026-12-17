import Foundation
import Testing

@testable import MacRunCore

@Suite struct SSHDKeysFileTests {
    private static let home = "/Users/builder"

    /// The comment-free text of this Mac's files, recorded as `builder` read them.
    private static let macSSHDConfig = """
        # This is the sshd server system-wide configuration file.
        Include /etc/ssh/sshd_config.d/*

        #AuthorizedKeysFile\t.ssh/authorized_keys .ssh/authorized_keys2
        AuthorizedKeysFile\t.ssh/authorized_keys
        Subsystem\tsftp\t/usr/libexec/sftp-server
        """
    private static let builderConfig = """
        PasswordAuthentication no
        AllowUsers builder rhif
        ClientAliveInterval 30
        """
    private static let macOSConfig = "UsePAM yes\nAcceptEnv LANG LC_*\nInclude /etc/ssh/crypto.conf\n"
    private static let macNodeConfig = "Match User builder\n  AuthorizedKeysFile /etc/ssh/authorized_keys/%u\n"

    private func find(
        _ texts: [String: String], includes: [String: [String]] = [:], user: String = "builder"
    ) -> SSHDKeysLocation {
        let files = SSHDConfigFiles(readText: { texts[$0] }, expandPattern: { includes[$0] ?? [] })
        return SSHDKeysFileFinder(userName: user, homeDirectory: Self.home, files: files).find(configPath: "/etc/ssh/sshd_config")
    }

    private var macTexts: [String: String] {
        [
            "/etc/ssh/sshd_config": Self.macSSHDConfig,
            "/etc/ssh/sshd_config.d/100-builder.conf": Self.builderConfig,
            "/etc/ssh/sshd_config.d/100-macos.conf": Self.macOSConfig,
            "/etc/ssh/crypto.conf": "",
            "/etc/ssh/sshd_config.d/200-mac-node.conf": Self.macNodeConfig,
        ]
    }

    private let macIncludes = [
        "/etc/ssh/sshd_config.d/*": [
            "/etc/ssh/sshd_config.d/100-builder.conf", "/etc/ssh/sshd_config.d/100-macos.conf",
            "/etc/ssh/sshd_config.d/200-mac-node.conf",
        ]
    ]

    @Test func thisMacsMatchBlockPointsAtTheRootOwnedFileThroughAnInclude() {
        #expect(find(macTexts, includes: macIncludes) == .outsideHomeFile("/etc/ssh/authorized_keys/builder"))
    }

    @Test func theMatchBlockDoesNotApplyToAnotherUser() {
        #expect(find(macTexts, includes: macIncludes, user: "rhif") == .homeFile("/Users/builder/.ssh/authorized_keys"))
    }

    @Test func theLiteralPathOfAMatchBlockIsAccepted() {
        let texts = ["/etc/ssh/sshd_config": "Match User builder\nAuthorizedKeysFile /etc/ssh/authorized_keys/builder\n"]

        #expect(find(texts) == .outsideHomeFile("/etc/ssh/authorized_keys/builder"))
    }

    @Test func withoutTheMatchBlockTheGlobalSettingPointsAtBuildersOwnFile() {
        var texts = macTexts
        texts["/etc/ssh/sshd_config.d/200-mac-node.conf"] = ""

        #expect(find(texts, includes: macIncludes) == .homeFile("/Users/builder/.ssh/authorized_keys"))
    }

    @Test func theDefaultReadsBuildersOwnFile() {
        #expect(find(["/etc/ssh/sshd_config": "# nothing set\nUsePAM yes\n"]) == .homeFile("/Users/builder/.ssh/authorized_keys"))
    }

    @Test func theFirstValueWinsEvenWhenALaterBlockSetsAnother() {
        let texts = ["/etc/ssh/sshd_config": "AuthorizedKeysFile %h/.ssh/authorized_keys\nMatch User builder\nAuthorizedKeysFile /etc/x\n"]

        #expect(find(texts) == .homeFile("/Users/builder/.ssh/authorized_keys"))
    }

    @Test func aMatchBlockInAnIncludedFileEndsWithThatFile() {
        let texts = [
            "/etc/ssh/sshd_config": "Include /etc/ssh/other.conf\nAuthorizedKeysFile /etc/ssh/keys/%u\n",
            "/etc/ssh/other.conf": "Match User someoneelse\nUsePAM yes\n",
        ]

        #expect(find(texts, includes: ["/etc/ssh/other.conf": ["/etc/ssh/other.conf"]]) == .outsideHomeFile("/etc/ssh/keys/builder"))
    }

    @Test func aRelativeIncludeIsReadFromTheSSHFolder() {
        let texts = [
            "/etc/ssh/sshd_config": "Include extra.conf\n",
            "/etc/ssh/extra.conf": "AuthorizedKeysFile\t/etc/ssh/keys/%u # comment\n",
        ]

        #expect(find(texts, includes: ["/etc/ssh/extra.conf": ["/etc/ssh/extra.conf"]]) == .outsideHomeFile("/etc/ssh/keys/builder"))
    }

    @Test func aMatchBlockItCannotEvaluateThatSetsTheFileMakesItUndetermined() {
        let texts = [
            "/etc/ssh/sshd_config":
                "Match Address 192.168.1.0/24\nAuthorizedKeysFile /etc/ssh/keys/%u\nMatch all\nAuthorizedKeysFile .ssh/authorized_keys\n"
        ]

        guard case .undetermined(let reason) = find(texts) else { Issue.record("expected undetermined"); return }
        #expect(reason.contains("AuthorizedKeysFile in /etc/ssh/sshd_config line 2"))
        #expect(reason.contains("Match Address 192.168.1.0/24"))
    }

    @Test func aMatchBlockItCannotEvaluateThatSetsNothingRelevantIsIgnored() {
        let texts = ["/etc/ssh/sshd_config": "Match Address 10.0.0.0/8\nPasswordAuthentication yes\nMatch all\nUsePAM yes\n"]

        #expect(find(texts) == .homeFile("/Users/builder/.ssh/authorized_keys"))
    }

    @Test func aMatchOnAnythingButTheUserIsUndeterminedEvenWhenItIsAll() {
        for match in ["Match User builder Group staff", "Match all"] {
            let texts = ["/etc/ssh/sshd_config": match + "\nAuthorizedKeysFile /etc/ssh/keys/%u\n"]

            guard case .undetermined(let reason) = find(texts) else { Issue.record("expected undetermined for \(match)"); return }
            #expect(reason.contains(match))
        }
    }

    @Test func anAuthorizedKeysCommandMakesItUndetermined() {
        let texts = ["/etc/ssh/sshd_config": "AuthorizedKeysCommand /usr/local/bin/keys %u\nAuthorizedKeysFile /etc/ssh/keys/%u\n"]

        guard case .undetermined(let reason) = find(texts) else { Issue.record("expected undetermined"); return }
        #expect(reason.contains("AuthorizedKeysCommand /usr/local/bin/keys %u"))
        #expect(find(["/etc/ssh/sshd_config": "AuthorizedKeysCommand none\n"]) == .homeFile("/Users/builder/.ssh/authorized_keys"))
    }

    @Test func anUnreadableConfigFileMakesItUndeterminedAndNamesTheFile() {
        #expect(find([:]) == .undetermined("cannot read /etc/ssh/sshd_config"))
        let texts = ["/etc/ssh/sshd_config": "Include /etc/ssh/sshd_config.d/*\n"]
        let includes = ["/etc/ssh/sshd_config.d/*": ["/etc/ssh/sshd_config.d/secret.conf"]]

        #expect(find(texts, includes: includes) == .undetermined("cannot read /etc/ssh/sshd_config.d/secret.conf"))
    }

    @Test func anIncludeCycleStopsInsteadOfLooping() {
        let texts = ["/etc/ssh/sshd_config": "Include /etc/ssh/sshd_config\n"]

        guard case .undetermined = find(texts, includes: ["/etc/ssh/sshd_config": ["/etc/ssh/sshd_config"]]) else {
            Issue.record("expected undetermined")
            return
        }
    }

    @Test(arguments: [
        "AuthorizedKeysFile ~/.ssh/authorized_keys", "AuthorizedKeysFile /etc/ssh/a /etc/ssh/b",
        "AuthorizedKeysFile .ssh/authorized_keys /etc/ssh/keys", "AuthorizedKeysFile %t", "AuthorizedKeysFile none",
        "AuthorizedKeysFile .ssh/other_keys", "AuthorizedKeysFile /etc/../Users/builder/keys",
        "AuthorizedKeysFile /etc/ssh/keys$u", "AuthorizedKeysFile /etc/ssh/kéys",
    ])
    func wordsItDoesNotHandleAreUndetermined(line: String) {
        guard case .undetermined = find(["/etc/ssh/sshd_config": line]) else { Issue.record("expected undetermined for \(line)"); return }
    }

    @Test(arguments: ["AuthorizedKeysFile = /etc/ssh/keys/%u", "AuthorizedKeysFile=/etc/ssh/keys/%u", "AuthorizedKeysFile \"/etc/ssh/keys/%u\"", "Include \"/etc/ssh/a b\""])
    func aRelevantLineWithQuotesOrAnEqualsSignIsUndetermined(line: String) {
        guard case .undetermined(let reason) = find(["/etc/ssh/sshd_config": line]) else { Issue.record("expected undetermined for \(line)"); return }
        #expect(reason.contains("/etc/ssh/sshd_config line 1"))
    }

    @Test func quotesAndEqualsSignsOnOtherLinesAreIgnored() {
        let texts = ["/etc/ssh/sshd_config": "Banner \"/etc/issue net\"\nPermitUserEnvironment=no\n# AuthorizedKeysFile=x\n"]

        #expect(find(texts) == .homeFile("/Users/builder/.ssh/authorized_keys"))
    }

    @Test func matchesUserPatternListsWithWildcardsAndNegation() {
        #expect(SSHDKeysFileFinder.matchesPatternList("builder,rhif", "builder"))
        #expect(SSHDKeysFileFinder.matchesPatternList("b*", "builder"))
        #expect(!SSHDKeysFileFinder.matchesPatternList("*,!builder", "builder"))
        #expect(!SSHDKeysFileFinder.matchesPatternList("rhif", "builder"))
    }
}
