import Darwin
import Foundation
import GreedHelperProtocol
import Testing

@testable import GreedMacNet

private func greedsLiveProxy(_ rig: Rig) -> Bool {
    ProxyModeController.looksLikeGreeds(rig.fakes.preferences.committed("SVC-WIFI"))
}

/// The user turns Greed's proxy off by hand, on every service it was on.
private func clearGreeds(_ rig: Rig) {
    for id in ["SVC-WIFI", "SVC-USB"] { rig.fakes.preferences.setCommitted(id, nil) }
}

private func repoRoot() -> URL {
    var url = URL(fileURLWithPath: #filePath)
    while url.path != "/", !FileManager.default.fileExists(atPath: url.appendingPathComponent("Makefile").path) {
        url.deleteLastPathComponent()
    }
    return url
}

/// Runs a shell snippet; returns its status and everything it printed.
private func bash(_ script: String, arguments: [String] = [], in directory: String? = nil) throws -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = ["-c", script, "bash"] + arguments
    if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

/// A throwaway IPA whose app carries a profile (CMS-signed with a throwaway key) listing one throwaway certificate.
/// Nothing in it is a real signature or identity.
private func makeFakeIPA(in dir: String, certificateDays: Int, profileDays: Int) throws -> String {
    let script = #"""
    set -e
    cd "$1"
    rm -rf pkg && mkdir -p pkg/Payload/T.app
    /usr/bin/openssl ecparam -name prime256v1 -genkey -noout -out k.pem 2>/dev/null
    /usr/bin/openssl req -x509 -new -key k.pem -subj "/CN=Greed Test Certificate" -days "$2" -out c.pem
    CERT_B64="$(/usr/bin/openssl x509 -in c.pem -outform DER | /usr/bin/base64 | tr -d '\n')"
    EXPIRY="$(date -u -v+"$3"d +%Y-%m-%dT%H:%M:%SZ)"
    cat > prof.plist <<PLIST
    <?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0"><dict>
    <key>Name</key><string>Synthetic</string>
    <key>ExpirationDate</key><date>$EXPIRY</date>
    <key>DeveloperCertificates</key><array><data>$CERT_B64</data></array>
    <key>Entitlements</key><dict><key>application-identifier</key><string>AAAAAAAAAA.x.y</string></dict>
    </dict></plist>
    PLIST
    /usr/bin/openssl smime -sign -nodetach -binary -outform DER -signer c.pem -inkey k.pem -in prof.plist -out pkg/Payload/T.app/embedded.mobileprovision
    cat > pkg/Payload/T.app/Info.plist <<PLIST
    <?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>x.y</string><key>CFBundleExecutable</key><string>T</string>
    <key>UIBackgroundModes</key><array><string>audio</string><string>location</string></array>
    <key>NSLocationWhenInUseUsageDescription</key><string>x</string>
    <key>NSLocationAlwaysAndWhenInUseUsageDescription</key><string>x</string>
    <key>NSLocalNetworkUsageDescription</key><string>x</string>
    <key>NSBonjourServices</key><array><string>_greed._tcp</string></array>
    <key>UIFileSharingEnabled</key><true/><key>LSSupportsOpeningDocumentsInPlace</key><true/>
    </dict></plist>
    PLIST
    (cd pkg && /usr/bin/zip -qr ../test.ipa Payload)
    """#
    let result = try bash(script, arguments: [dir, String(certificateDays), String(profileDays)])
    guard result.status == 0 else { throw TestFailure("could not build the fake IPA: \(result.output)") }
    return dir + "/test.ipa"
}

extension MacNetTests {
    /// Regressions for the review of the final-review fixes.
    @Suite struct PostReviewTests {
        // MARK: a set-aside journal is remembered

        /// Enable, lose the journal (corrupt), disconnect: Greed's proxy is still on and the journal is set aside.
        private func quarantinedRig() throws -> Rig {
            let rig = Rig()
            let first = try rig.session()
            _ = try rig.enableProxy(first)
            rig.fakes.journal.makeUnreadable()
            rig.service.disconnect(session: first)
            #expect(rig.fakes.journal.quarantined)
            #expect(greedsLiveProxy(rig), "the live settings are still Greed's")
            return rig
        }

        @Test func aSecondEnableAfterAQuarantineStillRefusesWhileGreedsProxyIsOn() throws {
            let rig = try quarantinedRig()
            let s = try rig.session()
            for _ in 0..<2 {
                let reply = try rig.enableProxy(s)
                #expect(reply.ok == false)
                #expect(reply.error?.message.contains("127.0.0.1") == true)
            }
            #expect(rig.fakes.journal.stored == nil, "Greed's own values must never become the saved originals")
            // The user switched it off: now it may go ahead, with originals that are not Greed's.
            clearGreeds(rig)
            #expect(try rig.enableProxy(s).ok)
            let original = rig.fakes.journal.stored?.entries.first { $0.serviceID == "SVC-WIFI" }?.original
            #expect(original == nil)
            rig.service.disconnect(session: s)
            #expect(rig.fakes.preferences.committed("SVC-WIFI") == nil)
        }

        /// Charles, Clash and Proxyman listen on 127.0.0.1 too. They are not Greed's.
        @Test func anotherLocalProxyToolDoesNotBlockAfterAQuarantine() throws {
            let rig = try quarantinedRig()
            let s = try rig.session()
            let other: [String: PlistValue] = ["HTTPEnable": .int(1), "HTTPProxy": .string("127.0.0.1"), "HTTPPort": .int(8888)]
            clearGreeds(rig)
            rig.fakes.preferences.setCommitted("SVC-WIFI", other)
            #expect(ProxyModeController.looksLikeGreeds(other) == false)
            #expect(try rig.enableProxy(s).ok, "an enabled proxy on 127.0.0.1:8888 is somebody else's")
        }

        @Test func restoreWithNoJournalAfterAQuarantineAcceptsAnotherLocalProxyAndNamesGreedsPort() throws {
            let rig = try quarantinedRig()
            let s = try rig.session()
            let refused = try #require(rig.send(s, .restore).result?.restore)
            #expect(refused.errors.contains { $0.contains("127.0.0.1:47080") })
            clearGreeds(rig)
            rig.fakes.preferences.setCommitted("SVC-WIFI", ["SOCKSEnable": .int(1), "SOCKSProxy": .string("127.0.0.1"), "SOCKSPort": .int(7890)])
            let clean = try #require(rig.send(s, .restore).result?.restore)
            #expect(clean.errors.isEmpty)
        }

        @Test func tunnelUpAfterAQuarantineRefusesWhileGreedsProxyIsOnAndTheRetryDoesNotSlipThrough() throws {
            let rig = try quarantinedRig()
            let s = try rig.session()
            #expect(try rig.tunnelUp(s).ok == false)
            #expect(try rig.tunnelUp(s).ok == false, "the retry must not succeed beside Greed's stale proxy")
            clearGreeds(rig)
            #expect(try rig.tunnelUp(s).ok)
        }

        @Test func aSecondRestoreAfterAQuarantineStillReportsTheProblem() throws {
            let rig = try quarantinedRig()
            let s = try rig.session()
            for _ in 0..<2 {
                let report = try #require(rig.send(s, .restore).result?.restore)
                #expect(!report.errors.isEmpty, "restore-and-exit and the uninstaller rely on this to keep refusing")
            }
            clearGreeds(rig)
            let clean = try #require(rig.send(s, .restore).result?.restore)
            #expect(clean.errors.isEmpty)
        }

        @Test func aProxyOnAnotherPortOnLocalhostThatIsNotEnabledIsNotGreeds() {
            #expect(ProxyModeController.looksLikeGreeds(["HTTPEnable": .int(0), "HTTPProxy": .string("127.0.0.1")]) == false)
            #expect(ProxyModeController.looksLikeGreeds(["SOCKSEnable": .int(1), "SOCKSProxy": .string("proxy.corp.example")]) == false)
            #expect(ProxyModeController.looksLikeGreeds(["SOCKSEnable": .int(1), "SOCKSProxy": .string("127.0.0.1"), "SOCKSPort": .int(47081)]))
            #expect(ProxyModeController.looksLikeGreeds(ProxyTemplate.applied(over: nil, socksPort: 47080, extraBypass: [])))
            #expect(ProxyModeController.looksLikeGreeds(["SOCKSEnable": .int(1), "SOCKSProxy": .string("127.0.0.1"), "SOCKSPort": .int(7890)]) == false)
            #expect(ProxyModeController.looksLikeGreeds(["SOCKSEnable": .int(1), "SOCKSProxy": .string("127.0.0.1")]) == false, "no port, no match")
        }

        // MARK: an edited bypass list keeps the user's own entries

        @Test func anEditedBypassListKeepsTheOriginalAndTheNewEntryAndDropsGreedsDefaults() throws {
            let rig = Rig()
            rig.fakes.preferences.setCommitted("SVC-WIFI", [
                "HTTPEnable": .int(1), "HTTPProxy": .string("proxy.corp.example"), "HTTPPort": .int(3128),
                "ExceptionsList": .array([.string("*.corp")]),
            ])
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            var live = try #require(rig.fakes.preferences.committed("SVC-WIFI"))
            guard case .array(var list)? = live["ExceptionsList"] else { throw TestFailure("no list") }
            list.append(.string("extra.example"))
            live["ExceptionsList"] = .array(list)
            rig.fakes.preferences.setCommitted("SVC-WIFI", live)
            _ = rig.send(s, .restore)
            let after = try #require(rig.fakes.preferences.committed("SVC-WIFI"))
            #expect(after["HTTPProxy"] == .string("proxy.corp.example"))
            #expect(after["ExceptionsList"] == .array([.string("extra.example"), .string("*.corp")]))
        }

        @Test func anEditedBypassListWithNoOriginalListEndsUpWithOnlyTheEdit() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            var live = try #require(rig.fakes.preferences.committed("SVC-WIFI"))
            guard case .array(var list)? = live["ExceptionsList"] else { throw TestFailure("no list") }
            list.append(.string("extra.example"))
            live["ExceptionsList"] = .array(list)
            rig.fakes.preferences.setCommitted("SVC-WIFI", live)
            _ = rig.send(s, .restore)
            #expect(rig.fakes.preferences.committed("SVC-WIFI")?["ExceptionsList"] == .array([.string("extra.example")]))
        }

        // MARK: the pending port belongs to the session that owned it

        @Test func aNewSessionIsNotKickedForAPortAnEarlierSessionOwned() throws {
            let rig = Rig()
            let first = try rig.session()
            _ = try rig.enableProxy(first, port: 47080)
            rig.fakes.preferences.failNextLock(times: 1)
            rig.service.disconnect(session: first)
            #expect(rig.fakes.journal.stored != nil)
            rig.fakes.ports.denyAll()
            let second = try rig.session()
            let ping = rig.send(second, .ping)
            #expect(ping.ok, "this client never owned 47080: \(String(describing: ping.error))")
            #expect(rig.send(second, .status).ok, "and its session is still alive")
        }

        // MARK: a refusal that started nothing is not a failed start

        @Test func aLeftoverJournalThatCannotBeRestoredDoesNotBecomeAStartFailedRecord() throws {
            let rig = Rig()
            let first = try rig.session()
            _ = try rig.enableProxy(first)
            rig.fakes.preferences.failNextLock()
            rig.service.disconnect(session: first)
            let s = try rig.session()
            #expect(rig.state(s)?.lastRestore?.reason == .clientDisconnected)
            rig.fakes.preferences.failNextLock()
            #expect(try rig.enableProxy(s).ok == false)
            #expect(rig.state(s)?.lastRestore?.reason == .clientDisconnected)
            rig.fakes.preferences.failNextLock()
            #expect(try rig.tunnelUp(s).ok == false)
            #expect(rig.state(s)?.lastRestore?.reason == .clientDisconnected, "tunnel.up started nothing either")
            #expect(rig.fakes.journal.stored != nil)
            rig.fakes.clock.advance(by: 5.1)
            #expect(rig.fakes.journal.stored == nil, "a retry is still armed for the leftover journal")
        }

        // MARK: a stale retry must not tear down a live proxy

        @Test func aRetryScheduledByAFailedDisableDoesNotTearDownTheProxyTheClientSwitchedBackOn() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            rig.fakes.preferences.failNextLock()
            _ = rig.send(s, .proxyDisable)
            #expect(rig.fakes.journal.stored != nil)
            #expect(try rig.enableProxy(s).ok)
            rig.fakes.clock.advance(by: 5.1)
            #expect(rig.fakes.journal.stored != nil, "a stale retry must not tear down a live proxy")
            #expect(rig.state(s)?.mode == .proxy)
        }

        // MARK: the real journal file store

        private func tempStore() throws -> (String, FileJournalStore) {
            let dir = try makeTempDirectory()
            return (dir, FileJournalStore(path: dir + "/Greed/journal.plist"))
        }

        private var sample: Journal {
            Journal(bootID: "B", socksPort: 47080, createdAt: "2030-01-01T00:00:00Z", entries: [
                JournalEntry(serviceID: "S", serviceName: "Wi-Fi", original: nil, applied: ["HTTPEnable": .int(1)])
            ])
        }

        @Test func aCorruptJournalIsReportedAsUnreadable() throws {
            let (dir, store) = try tempStore()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            try store.writeDurably(sample)
            try Data("not a plist".utf8).write(to: URL(fileURLWithPath: dir + "/Greed/journal.plist"))
            #expect(throws: JournalUnreadable.self) { try store.load() }
            let wrongShape = try PlistCoding.serialize(.dict(["Version": .int(1)]))
            try wrongShape.write(to: URL(fileURLWithPath: dir + "/Greed/journal.plist"))
            #expect(throws: JournalUnreadable.self) { try store.load() }
        }

        @Test func aJournalFromAnotherFormatVersionIsLeftInPlace() throws {
            let (dir, store) = try tempStore()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            try store.writeDurably(sample)
            let newer = try PlistCoding.serialize(.dict(["Version": .int(Journal.currentVersion + 1)]))
            try newer.write(to: URL(fileURLWithPath: dir + "/Greed/journal.plist"))
            do { _ = try store.load(); Issue.record("expected a failure") } catch {
                #expect(!(error is JournalUnreadable), "it is not corrupt, so nothing may move it aside")
            }
            #expect(FileManager.default.fileExists(atPath: dir + "/Greed/journal.plist"))
        }

        @Test func quarantineKeepsEveryCopyAndIsRememberedUntilChecked() throws {
            let (dir, store) = try tempStore()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let journal = URL(fileURLWithPath: dir + "/Greed/journal.plist")
            try store.writeDurably(sample)
            try Data("first".utf8).write(to: journal)
            try store.quarantine()
            #expect(!FileManager.default.fileExists(atPath: journal.path))
            #expect(store.status().present == false)
            #expect(store.hasUnacknowledgedQuarantine())
            try Data("second".utf8).write(to: journal)
            try store.quarantine()
            #expect(try String(contentsOfFile: dir + "/Greed/journal.plist.unreadable", encoding: .utf8) == "first")
            #expect(try String(contentsOfFile: dir + "/Greed/journal.plist.unreadable.1", encoding: .utf8) == "second")
            try store.quarantine()  // nothing there: not an error
            // A fresh store object over the same directory (a restarted helper) still knows.
            #expect(FileJournalStore(path: journal.path).hasUnacknowledgedQuarantine())
            try store.acknowledgeQuarantine()
            #expect(store.hasUnacknowledgedQuarantine() == false)
            #expect(FileManager.default.fileExists(atPath: dir + "/Greed/journal.plist.reviewed"))
            #expect(FileManager.default.fileExists(atPath: dir + "/Greed/journal.plist.reviewed.1"))
        }

        // MARK: exit codes

        @Test func theRestoreAndExitCodeFollowsTheRecovery() {
            #expect(BootRecovery(didWork: true, errors: [], leftAlone: []).exitCode == 0)
            #expect(BootRecovery(didWork: true, errors: [], leftAlone: ["Wi-Fi"]).exitCode == 3)
            #expect(BootRecovery(didWork: true, errors: ["x"], leftAlone: ["Wi-Fi"]).exitCode == 2)
        }

        // MARK: inspect-signed-ipa.sh reads the certificates too

        private func inspect(certificateDays: Int, profileDays: Int) throws -> String {
            guard FileManager.default.isExecutableFile(atPath: "/usr/bin/openssl") else { throw TestFailure("no /usr/bin/openssl") }
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let ipa = try makeFakeIPA(in: dir, certificateDays: certificateDays, profileDays: profileDays)
            let script = repoRoot().appendingPathComponent("scripts/inspect-signed-ipa.sh").path
            return try bash("\"$1\" \"$2\" \"$2\"", arguments: [script, ipa]).output
        }

        @Test func theScriptNamesTheCertificateWhenItExpiresBeforeTheProfile() throws {
            let out = try inspect(certificateDays: 3, profileDays: 300)
            #expect(out.contains("certificate 1 expires:"))
            #expect(out.contains("profile expires:"))
            #expect(out.contains("first to expire:     certificate 1"), "\(out)")
            #expect(out.contains("PROBLEM: certificate 1 expires in under 7 days"))
            #expect(!out.contains("PROBLEM: the provisioning profile expires"))
        }

        @Test func theScriptNamesTheProfileWhenItExpiresBeforeTheCertificate() throws {
            let out = try inspect(certificateDays: 400, profileDays: 3)
            #expect(out.contains("first to expire:     the provisioning profile"), "\(out)")
            #expect(out.contains("PROBLEM: the provisioning profile expires in under 7 days"))
            #expect(!out.contains("PROBLEM: certificate 1 expires"))
        }

        @Test func aFarAwayExpiryIsNotAProblem() throws {
            let out = try inspect(certificateDays: 400, profileDays: 300)
            #expect(out.contains("first to expire:     the provisioning profile"))
            #expect(!out.contains("expires in under"))
        }
    }
}
