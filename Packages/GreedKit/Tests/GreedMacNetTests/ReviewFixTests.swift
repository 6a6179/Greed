import Darwin
import Foundation
import GreedHelperProtocol
import Testing

@testable import GreedMacNet

private func repoRoot() -> URL {
    var url = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { url.deleteLastPathComponent() }
    return url
}

private func failingRestore(_ rig: Rig, then count: Int = 1) {
    rig.fakes.preferences.failNextLock(times: count)
}

extension MacNetTests {
    /// Regressions for the second review pass over the helper.
    @Suite struct ReviewFixTests {
        // MARK: uninstall must not destroy the journal after a failed restore

        @Test func uninstallIsRefusedWhenTheRestoreFailsAndNothingIsRemoved() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            failingRestore(rig)
            rig.log.clear()
            let reply = rig.reply(s, .uninstall)
            #expect(reply.response.ok == false)
            #expect(reply.response.error?.code == .backendFailure)
            #expect(reply.closeSession == false)
            #expect(reply.afterReply == nil)
            #expect(rig.fakes.journal.stored != nil, "the journal is the only way back")
            #expect(rig.log.entries.contains("uninstall.removeFiles") == false)
            // The session survives, so a second try works once the lock is free.
            let second = rig.reply(s, .uninstall)
            #expect(second.response.ok)
            #expect(rig.fakes.journal.stored == nil)
            #expect(second.afterReply != nil)
        }

        @Test func uninstallWithNothingToRestoreStillWorks() throws {
            let rig = Rig()
            let s = try rig.session()
            let reply = rig.reply(s, .uninstall)
            #expect(reply.response.ok)
            #expect(reply.afterReply != nil)
        }

        // MARK: a failed automatic restore is retried and keeps the helper alive

        @Test func aFailedRestoreAfterEOFIsRetriedWithBackOffAndOnlyThenTheHelperMayExit() throws {
            let rig = Rig(idleExit: 30)
            let exited = Guarded<Int>(0)
            rig.service.onIdleExit = { exited.with { $0 += 1 } }
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            failingRestore(rig, then: 2)  // the EOF restore and the first retry fail
            rig.service.disconnect(session: s)
            #expect(rig.fakes.journal.stored != nil)

            rig.fakes.clock.advance(by: 4.9)
            #expect(rig.fakes.journal.stored != nil)
            rig.fakes.clock.advance(by: 0.2)  // t = 5.1: the first retry runs and fails
            #expect(rig.fakes.journal.stored != nil)
            rig.fakes.clock.advance(by: 14)  // t = 19.1: the next one is due at 20
            #expect(rig.fakes.journal.stored != nil)
            rig.fakes.clock.advance(by: 1.5)  // t = 20.6: it succeeds
            #expect(rig.fakes.journal.stored == nil)
            #expect(exited.with { $0 } == 0, "the idle clock starts only now")
            rig.fakes.clock.advance(by: 31)
            #expect(exited.with { $0 } == 1)
        }

        @Test func theHelperDoesNotIdleExitWhileTheJournalIsStillThere() throws {
            let rig = Rig(idleExit: 30)
            let exited = Guarded<Int>(0)
            rig.service.onIdleExit = { exited.with { $0 += 1 } }
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            rig.fakes.preferences.failNextLock(times: 1000)
            rig.service.disconnect(session: s)
            rig.fakes.clock.advance(by: 6)
            #expect(exited.with { $0 } == 0)
            // Retries are bounded in rate (30 s once warmed up), never in number: the helper stays up.
            for _ in 0..<5 { rig.fakes.clock.advance(by: 31) }
            #expect(exited.with { $0 } == 0)
            #expect(rig.fakes.journal.stored != nil)
        }

        @Test func aFailedBootReplayIsRetried() throws {
            let rig = Rig(idleExit: 30)
            let exited = Guarded<Int>(0)
            rig.service.onIdleExit = { exited.with { $0 += 1 } }
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            // The previous helper died without restoring: a fresh service finds the journal.
            let journal = try #require(rig.fakes.journal.stored)
            let next = Rig(idleExit: 30)
            next.fakes.journal.setStored(journal)
            next.fakes.preferences.failNextLock()
            next.service.onIdleExit = { exited.with { $0 += 1 } }
            let recovery = next.service.bootRecovery()
            #expect(recovery.didWork)
            #expect(recovery.errors.isEmpty == false)
            next.service.scheduleInitialIdleExit()
            next.fakes.clock.advance(by: 6)
            #expect(next.fakes.journal.stored == nil)
            next.fakes.clock.advance(by: 31)
            #expect(exited.with { $0 } == 1)
        }

        @Test func aConnectingClientCancelsTheRetry() throws {
            let rig = Rig(idleExit: 30)
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            rig.fakes.preferences.failNextLock()
            rig.service.disconnect(session: s)
            let before = rig.log.entries.filter { $0 == "journal.remove" }.count
            let next = try rig.connect()
            rig.fakes.clock.advance(by: 10)
            #expect(rig.log.entries.filter { $0 == "journal.remove" }.count == before, "no restore runs under a live session")
            rig.service.disconnect(session: next)
            #expect(rig.fakes.journal.stored == nil, "the next disconnect restores")
        }

        // MARK: the restore reason outlives the helper

        @Test func theRestoreRecordIsKeptAndLoadedByTheNextHelper() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            rig.service.disconnect(session: s)
            let kept = try #require(rig.fakes.restoreRecords.stored)
            #expect(kept.reason == .clientDisconnected)

            let fakes = FakeBackendSet()
            fakes.store.seedPrimaryService()
            try fakes.restoreRecords.save(kept)
            let service = HelperService(
                config: HelperConfig(allowedUID: Rig.uid, idleExit: nil), backends: fakes.backends,
                identity: HelperIdentity(bootID: "B", pid: 1, makeServiceID: { "X" }), log: { _ in })
            guard case .accepted(let id) = service.connect(peer: PeerIdentity(uid: Rig.uid, pid: Rig.clientPID)) else { throw TestFailure("rejected") }
            let status = service.handle(session: id, envelope: HelperEnvelope(id: 1, request: .status))
            #expect(status.response.result?.state?.lastRestore == kept)
        }

        @Test func aNewModeClearsTheKeptRecord() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            rig.service.disconnect(session: s)
            #expect(rig.fakes.restoreRecords.stored != nil)
            let again = try rig.session()
            _ = try rig.enableProxy(again)
            #expect(rig.fakes.restoreRecords.stored == nil)
            #expect(rig.state(again)?.lastRestore == nil)
        }

        @Test func theFileRestoreRecordStoreRoundTripsAndClears() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let store = FileRestoreRecordStore(path: dir + "/last-restore.json")
            #expect(store.load() == nil)
            let record = RestoreRecord(reason: .pingTimeout, at: "2026-01-01T00:00:00Z", report: RestoreReport())
            try store.save(record)
            #expect(store.load() == record)
            var info = stat()
            #expect(stat(dir + "/last-restore.json", &info) == 0)
            #expect(info.st_mode & 0o777 == 0o644)
            #expect(FileManager.default.fileExists(atPath: dir + "/last-restore.json.tmp") == false)
            store.clear()
            #expect(store.load() == nil)
        }

        // MARK: uninstall removes everything the installer made

        @Test func theUninstallerListCoversTheLogTheTempJournalAndTheRecord() {
            let files = RealHelperUninstaller().files
            for path in [HelperPaths.journalTemp, HelperPaths.logFile, HelperPaths.restoreRecord, HelperPaths.journal, HelperPaths.helperConfig, HelperPaths.daemonPlist, HelperPaths.helperBinary, HelperPaths.tunBinary, HelperPaths.socket] {
                #expect(files.contains(path), "\(path) is not removed by the uninstall verb")
            }
        }

        @Test func aLeftoverTempJournalDoesNotKeepTheSupportDirectory() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let support = dir + "/Support"
            try FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: true)
            let files = [support + "/journal.plist", support + "/journal.plist.tmp", support + "/last-restore.json"]
            for f in files { FileManager.default.createFile(atPath: f, contents: Data("x".utf8)) }
            _ = try RealHelperUninstaller(files: files, directory: support).removeInstalledFiles()
            #expect(!FileManager.default.fileExists(atPath: support))
        }

        @Test func installDryRunNamesTheLogAndRefusesHalfAPin() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            for name in ["greedd", "greed-tun"] {
                FileManager.default.createFile(atPath: dir + "/" + name, contents: Data("x".utf8), attributes: [.posixPermissions: 0o755])
            }
            func run(_ args: [String]) throws -> (Int32, String) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = [repoRoot().appendingPathComponent("scripts/install-helper.sh").path] + args
                let out = Pipe()
                process.standardOutput = out
                process.standardError = out
                try process.run()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return (process.terminationStatus, String(decoding: data, as: UTF8.self))
            }
            let good = String(repeating: "0", count: 64)
            let half = try run(["--dry-run", "--sha256", "greedd=\(good)", dir, "501"])
            #expect(half.0 != 0)
            #expect(half.1.contains("for both greedd and greed-tun"))
            let bad = try run(["--dry-run", "--sha256", "greedd=xyz", "--sha256", "greed-tun=\(good)", dir, "501"])
            #expect(bad.0 != 0)
            let mismatch = try run(["--dry-run", "--sha256", "greedd=\(good)", "--sha256", "greed-tun=\(good)", dir, "501"])
            #expect(mismatch.0 == 0)
            #expect(mismatch.1.contains("does NOT match its pinned hash"), "a dry run says a real run would refuse")
            let unpinned = try run(["--dry-run", dir, "501"])
            #expect(unpinned.1.contains("no --sha256 pins given"))
            #expect(!unpinned.1.contains("chmod 755 /Library/PrivilegedHelperTools\n"), "the shared tools directory's mode is never rewritten")
        }

        @Test func theInstallerNeverRewritesTheSharedToolsDirectory() throws {
            let text = try String(contentsOf: repoRoot().appendingPathComponent("scripts/install-helper.sh"), encoding: .utf8)
            #expect(!text.contains("chmod 755 \"$TOOLS_DIR\""))
            #expect(!text.contains("chown root:wheel \"$TOOLS_DIR\"\n  chmod 755"))
            #expect(text.contains("chmod 1755 \"$TOOLS_DIR\""), "a directory the installer creates is created sticky")
        }

        @Test func uninstallDryRunNamesEveryFileOfTheFixedList() throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [repoRoot().appendingPathComponent("scripts/uninstall-helper.sh").path, "--dry-run"]
            let out = Pipe()
            process.standardOutput = out
            process.standardError = Pipe()
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self)
            for path in HelperPaths.installedFiles { #expect(text.contains(path), "uninstall dry run never mentions \(path)") }
        }

        // MARK: SIGPIPE

        @Test func theEngineStdinPipeNeverRaisesSIGPIPE() throws {
            let rig = try SpawnTests.Rig()
            defer { rig.cleanup() }
            let path = try rig.script("exits-at-once", "exit 70")
            var spare: [Int32] = [0, 0]
            #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &spare) == 0)
            defer { close(spare[0]); close(spare[1]) }
            let exitStatus = Guarded<Int32?>(nil)
            let utun = UtunDevice(fd: spare[0], name: "utun-test")
            let process = try rig.spawner.spawn(executable: path, utun: utun) { status in exitStatus.with { $0 = status } }
            #expect(waitUntil { exitStatus.with { $0 } != nil })
            #expect(exitStatus.with { $0 } == 70)

            // Install the default action so a missing guard would end this test process instead of returning EPIPE.
            let previous = signal(SIGPIPE, SIG_DFL)
            defer { signal(SIGPIPE, previous) }
            let big = Data(repeating: 0x41, count: 256 * 1024)
            #expect(throws: BackendError.self) { try process.writeConfig(big) }
        }

        // MARK: the shipped engine config is the one the harness tests

        @Test func theCompiledInEngineConfigEqualsTheTemplateTheEngineHarnessUses() throws {
            let template = try String(contentsOf: repoRoot().appendingPathComponent("Mac/GreedTun/engine-config.template.yml"), encoding: .utf8)
            for port in [UInt16(47080), 47095, 1024] {
                let expected = template.replacingOccurrences(of: "@SOCKS_PORT@", with: String(port))
                #expect(EngineConfig.render(socksPort: port).trimmingCharacters(in: .whitespacesAndNewlines) == expected.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }
}
