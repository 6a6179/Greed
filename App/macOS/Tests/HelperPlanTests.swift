import Foundation
import GreedHelperProtocol
import Testing

@Suite struct HelperPlanTests {
    static let bundle = URL(fileURLWithPath: "/Users/someone/My Apps/Greed's \"Copy\".app", isDirectory: true)

    nonisolated static func everythingExists(_ path: String) -> Bool { true }

    nonisolated static let hexA = String(repeating: "a", count: 64)
    nonisolated static let hexB = String(repeating: "b", count: 64)
    nonisolated static let pins = HelperPins(greedd: hexA, greedTun: hexB, installScript: "echo install \"$@\"\n", uninstallScript: "echo uninstall\n")

    /// Files whose digests match `pins`.
    nonisolated static func digest(_ path: String) -> String? {
        if path.hasSuffix("/greedd") { return hexA }
        if path.hasSuffix("/greed-tun") { return hexB }
        return nil
    }

    static func make(_ kind: HelperPlan.Kind, uid: UInt32 = 501, pins: HelperPins? = HelperPlanTests.pins, exists: (String) -> Bool = everythingExists, digest: (String) -> String? = HelperPlanTests.digest) throws -> HelperPlan {
        try HelperPlan.make(kind: kind, bundle: bundle, uid: uid, pins: pins, exists: exists, digest: digest)
    }

    @Test func installRunsTheCompiledInScriptTextNotAFileFromTheBundle() throws {
        let plan = try Self.make(.install)
        #expect(plan.sourceDirectory == "/Users/someone/My Apps/Greed's \"Copy\".app/Contents/Helpers")
        #expect(plan.shellArguments == ["-c", Self.pins.installScript, "install-helper.sh", "--sha256", "greedd=\(Self.hexA)", "--sha256", "greed-tun=\(Self.hexB)", plan.sourceDirectory, "501"])
        #expect(plan.dryRunArguments == ["-c", Self.pins.installScript, "install-helper.sh", "--dry-run", "--sha256", "greedd=\(Self.hexA)", "--sha256", "greed-tun=\(Self.hexB)", plan.sourceDirectory, "501"])
        // Nothing handed to the root shell is a path inside the app bundle except the directory root copies FROM and hashes.
        #expect(plan.shellArguments.filter { $0.contains("Contents/Resources") }.isEmpty)
    }

    @Test func uninstallPlanUsesTheCompiledInUninstallScript() throws {
        let plan = try Self.make(.uninstall) { $0.hasSuffix("never") }
        #expect(plan.shellArguments == ["-c", Self.pins.uninstallScript, "uninstall-helper.sh"])
        #expect(plan.dryRunArguments == ["-c", Self.pins.uninstallScript, "uninstall-helper.sh", "--dry-run"])
    }

    @Test func aBuildWithoutPinsRefusesToInstallButKeepsTheBundleCheck() {
        #expect(throws: HelperPlan.Problem.notPinned) { try Self.make(.install, pins: nil) }
        #expect(throws: HelperPlan.Problem.notPinned) { try Self.make(.uninstall, pins: nil) }
        let broken = HelperPins(greedd: "abc", greedTun: Self.hexB, installScript: "x", uninstallScript: "y")
        #expect(throws: HelperPlan.Problem.notPinned) { try Self.make(.install, pins: broken) }
        #expect(HelperPlan.bundleHasFiles(bundle: Self.bundle, exists: Self.everythingExists))
        #expect(!HelperPlan.bundleHasFiles(bundle: Self.bundle) { _ in false })
    }

    @Test func aSwappedHelperBinaryIsRefusedBeforeAnyPrompt() {
        #expect(throws: HelperPlan.Problem.modified("greedd")) { try Self.make(.install, digest: { $0.hasSuffix("/greedd") ? Self.hexB : Self.digest($0) }) }
        #expect(throws: HelperPlan.Problem.modified("greed-tun")) { try Self.make(.update, digest: { $0.hasSuffix("/greedd") ? Self.hexA : nil }) }
    }

    @Test func missingFilesExplainThemselves() {
        #expect(throws: HelperPlan.Problem.missing("greed-tun engine binary")) { try Self.make(.install) { !$0.hasSuffix("greed-tun") } }
        #expect(throws: HelperPlan.Problem.missing("greedd helper binary")) { try Self.make(.install) { !$0.hasSuffix("/greedd") } }
    }

    @Test func theRefusalsAreShortButStillBlock() {
        #expect(HelperPlan.Problem.notPinned.description == "Not built with make mac. Build it that way, or use sudo scripts/install-helper.sh.")
        #expect(HelperPlan.Problem.modified("greedd").description == "greedd was modified. Download Greed again.")
        #expect(HelperPlan.Problem.missing("greedd helper binary").description == "No greedd helper binary. Build with make mac.")
        #expect(throws: HelperPlan.Problem.invalid("Run Greed as your own user.")) { try Self.make(.install, uid: 0) }
    }

    @Test func rootIsRefused() {
        #expect(throws: HelperPlan.Problem.self) { try Self.make(.install, uid: 0) }
    }

    @Test func listsEveryFileTheInstallerWrites() throws {
        let plan = try Self.make(.install)
        let paths = Set(plan.items.map(\.path))
        for expected in HelperPaths.installedFiles where expected != HelperPaths.journalTemp {
            #expect(paths.contains(expected), "\(expected) is not listed")
        }
        #expect(plan.explanation.contains { $0.contains("uid 501") })
    }

    @Test func theExplanationIsThreeShortLinesBeforeThePasswordPrompt() throws {
        let install = try Self.make(.install).explanation
        #expect(install == [
            "Installs a root helper (greedd) and a tunnel engine in /Library.",
            "Only your account (uid 501) can use it. It sets proxy and tunnel settings, nothing else.",
            "It restores your network if Greed quits or crashes. Deleting Greed.app leaves it installed.",
        ])
        let update = try Self.make(.update).explanation
        #expect(update.first == "Replaces the root helper (greedd) and tunnel engine in /Library.")
        #expect(update.dropFirst() == install.dropFirst())
        #expect(try Self.make(.uninstall).explanation == ["Restores your network, then removes the files below.", "No password needed if the helper is running."])
    }

    @Test func everyListedFileHasAShortDescription() throws {
        for item in try Self.make(.install).items { #expect(item.what.count <= 30, "\(item.path)") }
    }

    @Test func theWindowOffersTheActionsThatFitTheSetup() {
        #expect(HelperPlan.kinds(for: .notInstalled) == [.install])
        #expect(HelperPlan.kinds(for: .installed(version: "1.0.0")) == [.uninstall])
        // The same version can be an older build: then Update comes first.
        #expect(HelperPlan.kinds(for: .installed(version: "1.0.0"), installedMatches: false) == [.update, .uninstall])
        #expect(HelperPlan.kinds(for: .notInstalled, installedMatches: false) == [.install])
        #expect(HelperPlan.status(for: .installed(version: "1.0.0"), installedMatches: false) == "Update available")
        #expect(HelperPlan.status(for: .installed(version: "1.0.0"), installedMatches: true) == "Installed")
        #expect(HelperPlan.status(for: .outdated(version: "0.9.0"), installedMatches: false) == "Update needed")
        #expect(HelperPlan.kinds(for: .outdated(version: "0.9.0")) == [.update, .uninstall])
        #expect(HelperPlan.kinds(for: .orphaned("x")) == [.install, .uninstall])
        #expect(HelperPlan.kinds(for: .devOverride(path: "/tmp/x")).isEmpty)
    }

    @Test func anInstalledHelperMatchesOnlyWhenBothFilesAreTheOnesThisBuildCarries() {
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64), c = String(repeating: "c", count: 64)
        let pins = HelperPins(greedd: a, greedTun: b, installScript: "i", uninstallScript: "u")
        let same: (String) -> String? = { $0 == HelperPaths.helperBinary ? a : b }
        #expect(HelperFreshness.installedMatches(pins: pins, digest: same))
        #expect(!HelperFreshness.installedMatches(pins: pins, digest: { $0 == HelperPaths.helperBinary ? c : b }), "an older greedd")
        #expect(!HelperFreshness.installedMatches(pins: pins, digest: { $0 == HelperPaths.helperBinary ? a : c }), "an older engine")
        #expect(!HelperFreshness.installedMatches(pins: pins, digest: { _ in nil }), "a file that cannot be read counts as different")
        // A build with no pins has no update to offer.
        #expect(HelperFreshness.installedMatches(pins: nil, digest: { _ in c }))
    }

    /// The paths the plan lists are the ones the installer script writes; a rename in one place must fail here.
    @Test func listedPathsMatchTheScript() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("scripts/install-helper.sh"), encoding: .utf8)
        for path in [HelperPaths.toolsDirectory, HelperPaths.supportDirectory] {
            #expect(script.contains(path), "install-helper.sh does not mention \(path)")
        }
        #expect(script.contains("app.greed.greedd"))
        #expect(script.contains("app.greed.greed-tun"))
        #expect(script.contains("LABEL=\"\(HelperPaths.label)\""))
        #expect(script.contains("LOG_FILE=\"/var/log/$LABEL.log\""))
        #expect(HelperPaths.logFile == "/var/log/\(HelperPaths.label).log")
        #expect(script.contains("SOCKET=\"/var/run/$LABEL.sock\""))
    }

    @Test func adminCommandQuotesEveryWordAndCompiles() async throws {
        let plan = try Self.make(.install)
        let args = try plan.adminOsascriptArguments()
        #expect(args.first == "-e")
        let script = try #require(args.last)
        #expect(script.hasPrefix("do shell script (quoted form of \"/bin/sh\")"))
        // /bin/sh, -c, the script, its name, two pins (four words), the directory and the uid: ten in all.
        #expect(script.components(separatedBy: "quoted form of").count - 1 == 10)
        #expect(script.hasSuffix("with administrator privileges"))
        // The quote and backslash in the bundle name must be escaped inside the AppleScript literal.
        #expect(script.contains("Greed's \\\"Copy\\\".app"))
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("greed-plan-\(UUID().uuidString).scpt")
        defer { try? FileManager.default.removeItem(at: out) }
        let result = try await AdminCommandTests.run("/usr/bin/osacompile", ["-e", script, "-o", out.path])
        #expect(result.status == 0, "osacompile said: \(result.stderr)")
    }
}
