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
