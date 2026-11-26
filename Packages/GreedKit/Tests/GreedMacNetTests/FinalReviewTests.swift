import Darwin
import Foundation
import GreedHelperProtocol
import Testing

@testable import GreedMacNet

private func repoRoot() -> URL {
    var url = URL(fileURLWithPath: #filePath)
    while url.path != "/", !FileManager.default.fileExists(atPath: url.appendingPathComponent("Makefile").path) {
        url.deleteLastPathComponent()
    }
    return url
}

private func lockAttempts(_ rig: Rig) -> Int { rig.log.entries.filter { $0 == "prefs.lock" }.count }

extension MacNetTests {
    /// Regressions for the third review pass over the helper: the fixes of the first two passes, reviewed.
    @Suite struct FinalReviewTests {
        // MARK: a bypass-list edit is not a reason to leave the service alone

        @Test func anEditedBypassListStillGetsTheProxyFlagsRestoredAndKeepsTheEdit() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            var live = try #require(rig.fakes.preferences.committed("SVC-WIFI"))
            live["ExceptionsList"] = .array([.string("*.corp.example")])
            rig.fakes.preferences.setCommitted("SVC-WIFI", live)
            let report = try #require(rig.send(s, .restore).result?.restore)
            #expect(report.proxyLeftAlone.isEmpty)
            #expect(report.proxyRestored.map(\.id).contains("SVC-WIFI"))
            let after = rig.fakes.preferences.committed("SVC-WIFI")
            #expect(after?["HTTPEnable"] == nil && after?["SOCKSEnable"] == nil, "Greed's proxy must be off")
            #expect(after?["ExceptionsList"] == .array([.string("*.corp.example")]), "the other tool's entry stays")
        }

        @Test func anEditedEnableFlagIsStillLeftAloneAndTheUninstallReplyCarriesIt() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            var live = try #require(rig.fakes.preferences.committed("SVC-WIFI"))
            live["HTTPEnable"] = .int(0)
            rig.fakes.preferences.setCommitted("SVC-WIFI", live)
            let reply = rig.reply(s, .uninstall)
            #expect(reply.response.ok)
            let left = reply.response.result?.restore?.proxyLeftAlone.map(\.id) ?? []
            #expect(left == ["SVC-WIFI"], "the app needs this to tell the user the settings were not touched")
        }

        @Test func bootRecoveryNamesTheServicesItLeftAlone() throws {
            // A second helper whose journal still holds the enable, with one service edited since.
            let rig2 = Rig()
            let s2 = try rig2.session()
            _ = try rig2.enableProxy(s2)
            var edited = try #require(rig2.fakes.preferences.committed("SVC-WIFI"))
            edited["SOCKSPort"] = .int(9999)
            rig2.fakes.preferences.setCommitted("SVC-WIFI", edited)
            let recovery = rig2.service.bootRecovery()
            #expect(recovery.leftAlone == ["Wi-Fi"])
            #expect(recovery.errors.isEmpty)
        }

        /// A text check only: nothing here runs the script (it needs root and the installed helper's path).
        @Test func theUninstallScriptMentionsExitThreeAsAWarning() throws {
            let text = try String(contentsOf: repoRoot().appendingPathComponent("scripts/uninstall-helper.sh"), encoding: .utf8)
            #expect(text.contains("-eq 3"))
            #expect(text.contains("WARNING"))
        }

        // MARK: uninstall removes what it can and says what it could not

        @Test func theUninstallerContinuesPastAFileItCannotRemove() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let stubborn = dir + "/stubborn"  // unlink() refuses a directory
            try FileManager.default.createDirectory(atPath: stubborn, withIntermediateDirectories: true)
            let plain = dir + "/plain"
            FileManager.default.createFile(atPath: plain, contents: Data("x".utf8))
            #expect(throws: BackendError.self) { try RealHelperUninstaller(files: [stubborn, plain], directory: nil).removeInstalledFiles() }
            #expect(!FileManager.default.fileExists(atPath: plain), "the file after the stubborn one must still be removed")
        }

        // MARK: an unreadable journal

        @Test func enableDoesNotOverwriteAnUnreadableJournalWithGreedsOwnValues() throws {
            let rig = Rig()
            rig.fakes.journal.makeUnreadable()
            let s = try rig.session()
            let reply = try rig.enableProxy(s)
            #expect(reply.ok == false)
            #expect(rig.fakes.journal.quarantined)
            #expect(rig.fakes.journal.stored == nil, "nothing was written over the damaged journal")
            #expect(rig.log.entries.contains { $0.hasPrefix("journal.write") } == false)
            #expect(rig.state(s)?.journal.present == false)
        }

        @Test func anUnreadableJournalIsSetAsideAndTheRetryLoopStops() throws {
            let rig = Rig(idleExit: 30)
            let exited = Guarded<Int>(0)
            rig.service.onIdleExit = { exited.with { $0 += 1 } }
            let s = try rig.session()
            rig.fakes.journal.makeUnreadable()
            rig.service.disconnect(session: s)
            #expect(rig.fakes.journal.quarantined)
            #expect(rig.fakes.journal.status().present == false)
            rig.fakes.clock.advance(by: 31)
            #expect(exited.with { $0 } == 1, "with the journal set aside the helper may idle out")
        }

        @Test func aJournalFromAnotherVersionStopsTheRetryLoopAndStillRefuses() throws {
            let rig = Rig(idleExit: 30)
            let exited = Guarded<Int>(0)
            rig.service.onIdleExit = { exited.with { $0 += 1 } }
            let s = try rig.session()
            rig.fakes.journal.makeForeignVersion(99)
            rig.service.disconnect(session: s)
            rig.log.clear()
            rig.fakes.clock.advance(by: 200)
            #expect(!rig.log.entries.contains { $0.contains("journal.load") }, "nothing may keep retrying a journal it cannot read")
            #expect(exited.with { $0 } == 1, "the helper may idle out; launchd starts it again for the next client")
            // The journal is still there, and the specific reason is what the next client is told.
            #expect(rig.fakes.journal.status().present)
            let s2 = try rig.session()
            let reply = try rig.enableProxy(s2)
            #expect(reply.ok == false)
            #expect(reply.error?.message.contains("different version of Greed") == true)
            #expect(reply.error?.message.contains("format 99") == true)
        }

        @Test func theUninstallRefusalNamesTheTerminalWayOut() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            rig.fakes.preferences.failNextLock()
            let reply = rig.reply(s, .uninstall)
            #expect(reply.response.error?.message.contains("uninstall-helper.sh --force") == true)
        }

        // MARK: a failed restore while the client stays connected

        @Test func aFailedDisableIsRetriedWhileTheClientStaysConnected() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            rig.fakes.preferences.failNextLock()
            let report = try #require(rig.send(s, .proxyDisable).result?.restore)
            #expect(!report.errors.isEmpty)
            #expect(rig.fakes.journal.stored != nil)
            rig.fakes.clock.advance(by: 5.1)
            #expect(rig.fakes.journal.stored == nil, "the retry restored it with the session still open")
        }

        @Test func aPortThatIsLostAfterAFailedRestoreIsStillCaught() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            rig.fakes.preferences.failNextLock()
            _ = rig.send(s, .proxyDisable)
            #expect(rig.fakes.journal.stored != nil)
            rig.fakes.ports.denyAll()
            let ping = rig.send(s, .ping)
            #expect(ping.error?.code == .portNotOwned)
            #expect(rig.fakes.journal.stored == nil)
        }

        @Test func aFailedEnableThatCannotRollBackIsRecordedAndRetried() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.preferences.failNextCommit()
            rig.fakes.preferences.failLock(afterSuccesses: 1)
            let reply = try rig.enableProxy(s)
            #expect(reply.ok == false)
            #expect(rig.fakes.journal.stored != nil, "the rollback could not take the lock")
            #expect(rig.state(s)?.lastRestore?.reason == .startFailed)
            rig.fakes.clock.advance(by: 5.1)
            #expect(rig.fakes.journal.stored == nil)
        }

        // MARK: tunnel.up reconciles a leftover journal

        @Test func tunnelUpPutsBackProxySettingsAFailedBootReplayLeftBehind() throws {
            let rig = Rig()
            let first = try rig.session()
            _ = try rig.enableProxy(first)
            rig.fakes.preferences.failNextLock()
            rig.service.disconnect(session: first)
            #expect(rig.fakes.journal.stored != nil)
            let second = try rig.session()
            let up = try rig.tunnelUp(second)
            #expect(up.ok, "\(String(describing: up.error))")
            #expect(rig.fakes.journal.stored == nil, "the old system proxy must not stay on beside the tunnel")
            #expect(rig.fakes.preferences.committed("SVC-WIFI") == nil)
        }

        // MARK: the retry schedule

        @Test func theRestoreRetryRunsAtFiveTwentyFiftyAndEightySeconds() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            rig.fakes.preferences.failNextLock(times: 5)
            let base = lockAttempts(rig)
            rig.service.disconnect(session: s)
            let checkpoints: [(Double, Int)] = [(4.9, 1), (0.2, 2), (14.8, 2), (0.4, 3), (29.5, 3), (0.6, 4), (29.5, 4), (0.6, 5)]
            for (step, attempts) in checkpoints {
                rig.fakes.clock.advance(by: step)
                #expect(lockAttempts(rig) - base == attempts)
            }
        }

        @Test func connectingDoesNotCancelThePendingRetry() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            rig.fakes.preferences.failNextLock()
            rig.service.disconnect(session: s)
            let before = rig.fakes.clock.pendingTimerCount
            _ = try rig.connect()
            #expect(rig.fakes.clock.pendingTimerCount == before + 1, "only the new session's heartbeat is added")
        }

        // MARK: restore by service id, not by the current Location's set

        @Test func aServiceOutsideTheCurrentSetIsStillRestored() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            rig.fakes.preferences.services.removeAll { $0.id == "SVC-WIFI" }  // another Location; the service still exists
            let report = try #require(rig.send(s, .restore).result?.restore)
            #expect(report.proxyMissing.isEmpty)
            #expect(report.proxyRestored.map(\.id).contains("SVC-WIFI"))
            #expect(rig.fakes.preferences.committed("SVC-WIFI") == nil)
            #expect(rig.fakes.journal.stored == nil)
        }

        @Test func aDeletedServiceIsStillReportedMissing() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            rig.fakes.preferences.deleteService("SVC-WIFI")
            let report = try #require(rig.send(s, .restore).result?.restore)
            #expect(report.proxyMissing.map(\.id) == ["SVC-WIFI"])
        }

        // MARK: documentation and scripts

        @Test func theReadmeSaysWhatTheHelperDoesAndHowToGetBack() throws {
            let readme = try String(contentsOf: repoRoot().appendingPathComponent("README.md"), encoding: .utf8)
            for needle in ["recurse-submodules", "uninstall-helper", "greed-restore", "root daemon", "Mac/", "Vendor/"] {
                #expect(readme.contains(needle), "README.md never mentions \(needle)")
            }
            #expect(!readme.contains("through `usbmuxd`. No admin rights"), "that claim is only true of the Direct mode")
            #expect(FileManager.default.fileExists(atPath: repoRoot().appendingPathComponent("docs/DECISIONS.md").path))
        }

        @Test func theDeviceTestsNeverLeaveTheShellInsidePackagesGreedKit() throws {
            let text = try String(contentsOf: repoRoot().appendingPathComponent("docs/DEVICE-TESTS.md"), encoding: .utf8)
            for line in text.split(separator: "\n") where line.contains("cd Packages/GreedKit") {
                #expect(line.contains("(cd Packages/GreedKit"), "a bare cd leaves later scripts/ paths broken: \(line)")
            }
        }

        @Test func inspectSignedIpaResolvesRelativePathsAgainstTheCallersDirectory() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            FileManager.default.createFile(atPath: dir + "/a.ipa", contents: Data("not a zip".utf8))
            FileManager.default.createFile(atPath: dir + "/b.ipa", contents: Data("not a zip".utf8))
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [repoRoot().appendingPathComponent("scripts/inspect-signed-ipa.sh").path, "a.ipa", "b.ipa"]
            process.currentDirectoryURL = URL(fileURLWithPath: dir)
            let err = Pipe()
            process.standardError = err
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            #expect(!text.contains("no such file"), "the files exist in the caller's directory: \(text)")
        }
    }
}
