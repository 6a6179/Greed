import Darwin
import Foundation
import GreedHelperProtocol
import Testing

@testable import GreedMacNet

extension MacNetTests {
    @Suite struct DaemonPlanTests {
        @Test func rootIgnoresDevFlagsWithALoggedRefusal() {
            for args in [["--dev-socket", "/tmp/x.sock", "--dry-run"], ["--dry-run"], ["--dev-socket", "/tmp/x.sock"], ["--ping-timeout", "2"], ["--dry-run", "--ping-timeout", "5", "--dev-socket", "/tmp/s"]] {
                let plan = DaemonLaunchPlan.decide(arguments: args, effectiveUID: 0)
                guard case .runReal(let note) = plan else {
                    Issue.record("root with \(args) gave \(plan)")
                    continue
                }
                #expect(note?.contains("refusing dev flags") == true, "\(args)")
            }
        }

        @Test func rootWithNoFlagsRunsForReal() {
            #expect(DaemonLaunchPlan.decide(arguments: [], effectiveUID: 0) == .runReal(ignoredDevFlags: nil))
        }

        @Test func unprivilegedNeedsBothDevFlags() {
            #expect(DaemonLaunchPlan.decide(arguments: ["--dev-socket", "/tmp/x.sock", "--dry-run"], effectiveUID: 501) == .runDev(socket: "/tmp/x.sock", pingTimeout: nil))
            #expect(DaemonLaunchPlan.decide(arguments: ["--dry-run", "--dev-socket", "/tmp/x.sock", "--ping-timeout", "1.5"], effectiveUID: 501) == .runDev(socket: "/tmp/x.sock", pingTimeout: 1.5))
            for args in [[], ["--dry-run"], ["--dev-socket", "/tmp/x.sock"], ["--ping-timeout", "2"]] {
                guard case .refuse = DaemonLaunchPlan.decide(arguments: args, effectiveUID: 501) else {
                    Issue.record("\(args) was not refused")
                    continue
                }
            }
        }

        @Test func badArgumentsAreRefusedForEveryone() {
            for uid: UInt32 in [0, 501] {
                for args in [["--bogus"], ["--dev-socket"], ["--ping-timeout"], ["--ping-timeout", "abc"], ["--ping-timeout", "0"], ["--ping-timeout", "99999"], ["/etc/passwd"]] {
                    guard case .refuse = DaemonLaunchPlan.decide(arguments: args, effectiveUID: uid) else {
                        Issue.record("\(args) as \(uid) was not refused")
                        continue
                    }
                }
            }
        }

        @Test func devSocketPathMustBeAbsoluteAndShort() {
            for path in ["rel.sock", "", "/" + String(repeating: "a", count: 110)] {
                guard case .refuse = DaemonLaunchPlan.decide(arguments: ["--dev-socket", path, "--dry-run"], effectiveUID: 501) else {
                    Issue.record("\(path.prefix(20)) accepted")
                    continue
                }
            }
        }

        @Test func restoreAndExitIsRootOnlyAndNeverMixesWithDevFlags() {
            #expect(DaemonLaunchPlan.decide(arguments: ["--restore-and-exit"], effectiveUID: 0) == .restoreAndExit)
            for args in [["--restore-and-exit"], ["--restore-and-exit", "--dry-run"]] {
                guard case .refuse = DaemonLaunchPlan.decide(arguments: args, effectiveUID: 501) else {
                    Issue.record("\(args) as a normal user was not refused")
                    continue
                }
            }
            guard case .refuse = DaemonLaunchPlan.decide(arguments: ["--restore-and-exit", "--dev-socket", "/tmp/s", "--dry-run"], effectiveUID: 0) else {
                Issue.record("restore with dev flags was not refused")
                return
            }
        }

        @Test func versionWorksForAnyone() {
            #expect(DaemonLaunchPlan.decide(arguments: ["--version"], effectiveUID: 0) == .printVersion)
            #expect(DaemonLaunchPlan.decide(arguments: ["--version"], effectiveUID: 501) == .printVersion)
        }
    }

    @Suite struct CommandPolicyTests {
        func allowed(_ path: String, _ args: [String], _ scope: CommandPolicy.Scope = .helper) -> Bool {
            (try? CommandPolicy.check(path, args, scope: scope)) != nil
        }

        @Test func theHelpersOwnCommandsAreAllowed() {
            #expect(allowed("/sbin/ifconfig", ["utun9", "inet", "198.18.0.1", "198.18.0.1", "netmask", "255.255.255.255", "mtu", "1500", "up"]))
            #expect(allowed("/sbin/ifconfig", ["utun9", "inet6", "fd67:7265:6564::1", "prefixlen", "128", "alias"]))
            #expect(allowed("/sbin/route", ["-q", "-n", "add", "-inet", "0.0.0.0/1", "-interface", "utun9"]))
            #expect(allowed("/sbin/route", ["-q", "-n", "add", "-inet6", "8000::/1", "-interface", "utun12"]))
            #expect(allowed("/sbin/route", ["-q", "-n", "add", "-inet", "-host", "198.18.0.2", "-interface", "utun9"]))
            #expect(allowed("/usr/bin/dscacheutil", ["-flushcache"]))
            #expect(allowed("/usr/bin/killall", ["-HUP", "mDNSResponder"]))
            #expect(allowed("/bin/launchctl", ["bootout", "system/app.greed.helper"]))
        }

        @Test func everythingElseIsRefused() {
            #expect(!allowed("/bin/sh", ["-c", "id"]))
            #expect(!allowed("/usr/bin/killall", ["Finder"]))
            #expect(!allowed("/usr/bin/killall", ["-9", "mDNSResponder"]))
            #expect(!allowed("/usr/bin/dscacheutil", ["-q", "host"]))
            #expect(!allowed("/sbin/ifconfig", ["en0", "down"]))
            #expect(!allowed("/sbin/ifconfig", ["utun9", "inet", "1.2.3.4; reboot"]))
            #expect(!allowed("/sbin/ifconfig", ["utun9", "rawcommand"]))
            #expect(!allowed("/sbin/route", ["-q", "-n", "add", "-inet", "0.0.0.0/1", "-interface", "en0"]))
            #expect(!allowed("/sbin/route", ["-q", "-n", "delete", "default"]))
            #expect(!allowed("/sbin/route", ["-q", "-n", "add", "-inet", "default", "10.0.0.1"]))
            #expect(!allowed("/sbin/route", ["-q", "-n", "add", "-inet", "0.0.0.0/1", "-interface", "utun9", "-ifscope", "en0"]))
            #expect(!allowed("/bin/launchctl", ["bootstrap", "system", "/tmp/x.plist"]))
            #expect(!allowed("/bin/launchctl", ["bootout", "system/com.apple.something"]))
            #expect(!allowed("/opt/homebrew/bin/sing-box", []))
            #expect(!allowed("/usr/sbin/networksetup", ["-setwebproxy", "Wi-Fi", "127.0.0.1", "1"]))
            #expect(!allowed("/sbin/ifconfig", ["utun99999", "up"]))
            #expect(!allowed("/sbin/ifconfig", ["utunX", "up"]))
        }

        @Test func readOnlyScopeAllowsOnlyQueries() {
            #expect(allowed("/usr/sbin/netstat", ["-rn", "-f", "inet"], .readOnly))
            #expect(allowed("/usr/sbin/scutil", ["--dns"], .readOnly))
            #expect(allowed("/usr/sbin/scutil", ["--proxy"], .readOnly))
            #expect(allowed("/sbin/route", ["-n", "get", "1.1.1.1"], .readOnly))
            #expect(allowed("/sbin/ifconfig", ["utun9"], .readOnly))
            #expect(!allowed("/sbin/ifconfig", ["utun9", "up"], .readOnly))
            #expect(!allowed("/sbin/route", ["-q", "-n", "add", "-inet", "0.0.0.0/1", "-interface", "utun9"], .readOnly))
            #expect(!allowed("/usr/bin/dscacheutil", ["-flushcache"], .readOnly))
            #expect(!allowed("/usr/bin/killall", ["-HUP", "mDNSResponder"], .readOnly))
            #expect(!allowed("/bin/launchctl", ["bootout", "system/app.greed.helper"], .readOnly))
        }

        @Test func scutilIsReadOnlyEvenForTheHelper() {
            #expect(!allowed("/usr/sbin/scutil", ["--set", "HostName", "x"]))
            #expect(!allowed("/usr/sbin/scutil", []))
        }

        @Test func theRealRunnerEnforcesThePolicyBeforeExecuting() {
            let readOnly = ProcessCommandRunner(scope: .readOnly)
            #expect(throws: BackendError.self) { try readOnly.run("/sbin/ifconfig", ["utun9", "inet", "1.2.3.4", "up"]) }
            #expect(throws: BackendError.self) { try readOnly.run("/bin/sh", ["-c", "true"]) }
            let helper = ProcessCommandRunner(scope: .helper)
            #expect(throws: BackendError.self) { try helper.run("/bin/sh", ["-c", "true"]) }
        }

        @Test func theRealRunnerRunsReadOnlyQueries() throws {
            let runner = ProcessCommandRunner(scope: .readOnly)
            let result = try runner.run("/usr/sbin/netstat", ["-rn", "-f", "inet"])
            #expect(result.status == 0)
            #expect(NetParsers.parseNetstat(result.stdout).isEmpty == false)
            let proxy = try runner.run("/usr/sbin/scutil", ["--proxy"])
            #expect(proxy.status == 0)
            // The dictionary is empty while a tunnel owns the primary service, so no particular key can be expected.
            #expect(proxy.stdout.contains("<dictionary>"))
        }
    }

    @Suite struct FileBackendTests {
        func tempJournal() throws -> (String, FileJournalStore) {
            let dir = try makeTempDirectory()
            return (dir, FileJournalStore(path: dir + "/Greed/journal.plist"))
        }

        let sample = Journal(
            bootID: "B", socksPort: 47080, createdAt: "2026-11-26T00:00:00Z",
            entries: [JournalEntry(serviceID: "S1", serviceName: "Wi-Fi", original: ["HTTPEnable": .int(0)], applied: ["HTTPEnable": .int(1)])])

        @Test func writeLoadRemoveRoundTrip() throws {
            let (dir, store) = try tempJournal()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            #expect(try store.load() == nil)
            #expect(store.status() == JournalStatus(present: false, serviceCount: 0))
            try store.writeDurably(sample)
            #expect(try store.load() == sample)
            #expect(store.status() == JournalStatus(present: true, serviceCount: 1))
            try store.remove()
            #expect(try store.load() == nil)
            try store.remove()
        }

        @Test func theJournalFileIsOwnerOnlyAndNoTempFileIsLeftBehind() throws {
            let (dir, store) = try tempJournal()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            try store.writeDurably(sample)
            var info = stat()
            #expect(stat(dir + "/Greed/journal.plist", &info) == 0)
            #expect(info.st_mode & 0o777 == 0o600)
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir + "/Greed") == ["journal.plist"])
        }

        @Test func aSecondWriteReplacesTheFirstAndAStaleTempFileDoesNotBlockIt() throws {
            let (dir, store) = try tempJournal()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            try store.writeDurably(sample)
            FileManager.default.createFile(atPath: dir + "/Greed/journal.plist.tmp", contents: Data("junk".utf8))
            var changed = sample
            changed.socksPort = 41999
            try store.writeDurably(changed)
            #expect(try store.load()?.socksPort == 41999)
        }

        @Test func aCorruptJournalThrowsAndStaysOnDisk() throws {
            let (dir, store) = try tempJournal()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            try store.writeDurably(sample)
            try Data("not a plist".utf8).write(to: URL(fileURLWithPath: dir + "/Greed/journal.plist"))
            #expect(throws: (any Error).self) { try store.load() }
            #expect(store.status().present, "an unreadable journal still counts as present")
        }

        @Test func theJournalDirectoryIsCreatedWhenMissing() throws {
            let (dir, store) = try tempJournal()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            #expect(isDir(dir + "/Greed") == false)
            try store.writeDurably(sample)
            #expect(isDir(dir + "/Greed"))
        }

        @Test func executableTrustRefusesWhatRootMustNotRun() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let me = getuid()
            let good = dir + "/greed-tun"
            FileManager.default.createFile(atPath: good, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir)
            try ExecutableTrust.check(good, owner: me)

            #expect(throws: BackendError.self) { try ExecutableTrust.check(good, owner: me &+ 1) }
            #expect(throws: BackendError.self) { try ExecutableTrust.check(dir + "/missing", owner: me) }

            let writable = dir + "/loose"
            FileManager.default.createFile(atPath: writable, contents: Data(), attributes: [.posixPermissions: 0o775])
            #expect(throws: BackendError.self) { try ExecutableTrust.check(writable, owner: me) }

            let notExecutable = dir + "/data"
            FileManager.default.createFile(atPath: notExecutable, contents: Data(), attributes: [.posixPermissions: 0o644])
            #expect(throws: BackendError.self) { try ExecutableTrust.check(notExecutable, owner: me) }

            let link = dir + "/link"
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: good)
            #expect(throws: BackendError.self) { try ExecutableTrust.check(link, owner: me) }

            try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: dir)
            #expect(throws: BackendError.self) { try ExecutableTrust.check(good, owner: me) }
        }

        @Test func helperConfigIsReadOnlyFromAProtectedFile() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let path = dir + "/helper.plist"
            let data = try PlistCoding.serialize(.dict(["AllowedUID": .int(501), "InstalledVersion": .string("1.0.0")]))
            try data.write(to: URL(fileURLWithPath: path))
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir)

            let config = try HelperConfigFile.load(path: path, requiredOwner: getuid())
            #expect(config == HelperConfigFile(allowedUID: 501, installedVersion: "1.0.0"))
            #expect(throws: BackendError.self) { try HelperConfigFile.load(path: path, requiredOwner: getuid() &+ 1) }

            try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: path)
            #expect(throws: BackendError.self) { try HelperConfigFile.load(path: path, requiredOwner: getuid()) }
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
            try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: dir)
            #expect(throws: BackendError.self) { try HelperConfigFile.load(path: path, requiredOwner: getuid()) }
        }

        @Test func helperConfigNeedsAValidUID() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            for value in [PlistValue.dict([:]), .dict(["AllowedUID": .string("501")]), .dict(["AllowedUID": .int(-1)]), .dict(["AllowedUID": .int(Int(UInt32.max) + 1)])] {
                let path = dir + "/h.plist"
                try PlistCoding.serialize(value).write(to: URL(fileURLWithPath: path))
                #expect(throws: BackendError.self) { try HelperConfigFile.load(path: path, requiredOwner: nil) }
            }
        }

        @Test func uninstallerRemovesTheFixedFileListAndTheEmptyDirectory() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let support = dir + "/Support"
            try FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: true)
            let files = [dir + "/a", dir + "/b", support + "/helper.plist", support + "/journal.plist"]
            for f in files { FileManager.default.createFile(atPath: f, contents: Data("x".utf8)) }
            FileManager.default.createFile(atPath: dir + "/unrelated", contents: Data("x".utf8))

            let uninstaller = RealHelperUninstaller(files: files + [dir + "/already-gone"], directory: support)
            let removed = try uninstaller.removeInstalledFiles()
            #expect(removed == files)
            #expect(FileManager.default.fileExists(atPath: dir + "/unrelated"))
            #expect(!FileManager.default.fileExists(atPath: support))
        }
    }
}
