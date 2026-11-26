import Foundation
import GreedHelperProtocol
import Testing

@testable import GreedMacNet

private func repoRoot() -> URL {
    var url = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { url.deleteLastPathComponent() }
    return url
}

private struct ScriptResult {
    var status: Int32
    var out: String
    var err: String
}

private func runScript(_ name: String, _ arguments: [String]) throws -> ScriptResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [repoRoot().appendingPathComponent("scripts/\(name)").path] + arguments
    let out = Pipe()
    let err = Pipe()
    process.standardOutput = out
    process.standardError = err
    try process.run()
    let outData = Guarded<Data>(Data())
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        outData.with { $0 = out.fileHandleForReading.readDataToEndOfFile() }
        group.leave()
    }
    let errData = err.fileHandleForReading.readDataToEndOfFile()
    group.wait()
    process.waitUntilExit()
    return ScriptResult(status: process.terminationStatus, out: String(decoding: outData.with { $0 }, as: UTF8.self), err: String(decoding: errData, as: UTF8.self))
}

private func makeSource(_ dir: String, names: [String] = ["greedd", "greed-tun"]) throws {
    for name in names {
        FileManager.default.createFile(atPath: dir + "/" + name, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
    }
}

extension MacNetTests {
    /// The scripts are never run for real here: they need root. These run them with --dry-run, which changes nothing.
    @Suite struct ScriptTests {
        @Test func installDryRunNamesEveryPathTheDaemonExpects() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            try makeSource(dir)
            let result = try runScript("install-helper.sh", ["--dry-run", dir, String(getuid())])
            #expect(result.status == 0, "\(result.err)")
            for path in [HelperPaths.helperBinary, HelperPaths.tunBinary, HelperPaths.daemonPlist, HelperPaths.helperConfig, HelperPaths.supportDirectory, HelperPaths.socket] {
                #expect(result.out.contains(path), "dry-run output never mentions \(path)")
            }
            #expect(result.out.contains("<string>\(HelperPaths.label)</string>"))
            #expect(result.out.contains("<key>AllowedUID</key>"))
            #expect(result.out.contains("<integer>\(getuid())</integer>"))
            #expect(result.out.contains("<integer>384</integer>"), "socket mode 0600, in decimal")
            #expect(result.out.contains("<key>RunAtLoad</key>"))
            #expect(result.out.contains("<string>\(HelperPaths.launchdSocketName)</string>") || result.out.contains("<key>\(HelperPaths.launchdSocketName)</key>"))
            #expect(result.out.contains("launchctl bootout system/\(HelperPaths.label)"))
            #expect(result.out.contains("launchctl bootstrap system \(HelperPaths.daemonPlist)"))
        }

        @Test func installDryRunTouchesNothing() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            try makeSource(dir)
            let before = FileManager.default.fileExists(atPath: HelperPaths.helperBinary)
            _ = try runScript("install-helper.sh", ["--dry-run", dir, String(getuid())])
            #expect(FileManager.default.fileExists(atPath: HelperPaths.helperBinary) == before)
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir).sorted() == ["greed-tun", "greedd"])
        }

        @Test func installRefusesBadArguments() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            try makeSource(dir)
            let uid = String(getuid())

            let cases: [(String, [String])] = [
                ("no arguments", []),
                ("one argument", [dir]),
                ("relative srcdir", ["relative/dir", uid]),
                ("non-numeric uid", [dir, "abc"]),
                ("uid with a command in it", [dir, "501; touch /tmp/pwned"]),
                ("uid 0", [dir, "0"]),
                ("negative uid", [dir, "-1"]),
                ("a uid nobody has", [dir, "59999"]),
                ("missing srcdir", ["/nonexistent-greed-dir", uid]),
                ("unknown flag", ["--frobnicate", dir, uid]),
            ]
            for (name, args) in cases {
                let result = try runScript("install-helper.sh", ["--dry-run"] + args)
                #expect(result.status != 0, "\(name) was accepted")
            }
            #expect(FileManager.default.fileExists(atPath: "/tmp/pwned") == false)
        }

        @Test func installRefusesSymlinksAndIncompleteSources() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let uid = String(getuid())

            let incomplete = dir + "/incomplete"
            try FileManager.default.createDirectory(atPath: incomplete, withIntermediateDirectories: true)
            try makeSource(incomplete, names: ["greedd"])
            #expect(try runScript("install-helper.sh", ["--dry-run", incomplete, uid]).status != 0)

            let linked = dir + "/linked"
            try FileManager.default.createDirectory(atPath: linked, withIntermediateDirectories: true)
            try makeSource(linked, names: ["greedd"])
            try FileManager.default.createSymbolicLink(atPath: linked + "/greed-tun", withDestinationPath: "/bin/ls")
            let symlinkFile = try runScript("install-helper.sh", ["--dry-run", linked, uid])
            #expect(symlinkFile.status != 0)
            #expect(symlinkFile.err.contains("symlink"))

            let real = dir + "/real"
            try FileManager.default.createDirectory(atPath: real, withIntermediateDirectories: true)
            try makeSource(real)
            let linkDir = dir + "/linkdir"
            try FileManager.default.createSymbolicLink(atPath: linkDir, withDestinationPath: real)
            let symlinkDir = try runScript("install-helper.sh", ["--dry-run", linkDir, uid])
            #expect(symlinkDir.status != 0)
            #expect(symlinkDir.err.contains("symlink"))

            let notExecutable = dir + "/noexec"
            try FileManager.default.createDirectory(atPath: notExecutable, withIntermediateDirectories: true)
            try makeSource(notExecutable)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: notExecutable + "/greedd")
            #expect(try runScript("install-helper.sh", ["--dry-run", notExecutable, uid]).status != 0)
        }

        @Test func installWithoutDryRunRefusesToRunAsANormalUser() throws {
            guard getuid() != 0 else { return }
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            try makeSource(dir)
            let result = try runScript("install-helper.sh", [dir, String(getuid())])
            #expect(result.status != 0)
            #expect(result.err.contains("run as root"))
        }

        @Test func uninstallDryRunRestoresFirstThenRemovesEveryInstalledFile() throws {
            let result = try runScript("uninstall-helper.sh", ["--dry-run"])
            #expect(result.status == 0, "\(result.err)")
            for path in [HelperPaths.helperBinary, HelperPaths.tunBinary, HelperPaths.daemonPlist, HelperPaths.helperConfig, HelperPaths.journal, HelperPaths.socket] {
                #expect(result.out.contains(path) || result.out.contains("not present: \(path)"), "\(path) is not handled")
            }
            let lines = result.out.split(separator: "\n").map(String.init)
            // Whatever is installed on this Mac, the restore step must come before the bootout and the removals.
            if let restore = lines.firstIndex(where: { $0.contains("--restore-and-exit") }) {
                let bootout = try #require(lines.firstIndex { $0.contains("launchctl bootout") })
                #expect(restore < bootout)
            }
            #expect(result.out.contains("launchctl bootout system/\(HelperPaths.label)"))
        }

        @Test func uninstallWithoutDryRunRefusesToRunAsANormalUser() throws {
            guard getuid() != 0 else { return }
            let result = try runScript("uninstall-helper.sh", [])
            #expect(result.status != 0)
            #expect(result.err.contains("run as root"))
        }

        @Test func uninstallRejectsUnknownArguments() throws {
            #expect(try runScript("uninstall-helper.sh", ["--dry-run", "--bogus"]).status == 64)
        }

        @Test func restoreScriptCheckIsReadOnlyAndFindsNothingForAnUnusedPort() throws {
            let result = try runScript("greed-restore.sh", ["--check", "59999"])
            #expect(result.status == 0, "\(result.err)")
            #expect(result.out.contains("no proxy pointing at 127.0.0.1:59999"))
        }

        @Test func restoreScriptDryRunNeedsNoPrivilegesAndRejectsBadPorts() throws {
            #expect(try runScript("greed-restore.sh", ["--dry-run", "59999"]).status == 0)
            #expect(try runScript("greed-restore.sh", ["--dry-run", "12a"]).status != 0)
            #expect(try runScript("greed-restore.sh", ["--wat"]).status == 64)
        }

        @Test func restoreScriptWithoutDryRunRefusesToRunAsANormalUser() throws {
            guard getuid() != 0 else { return }
            let result = try runScript("greed-restore.sh", [])
            #expect(result.status != 0)
            #expect(result.err.contains("needs root"))
        }

        @Test func everyScriptParsesWithBashAndSh() throws {
            for name in ["install-helper.sh", "uninstall-helper.sh", "greed-restore.sh"] {
                let path = repoRoot().appendingPathComponent("scripts/\(name)").path
                for shell in ["/bin/bash", "/bin/sh"] {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: shell)
                    p.arguments = ["-n", path]
                    try p.run()
                    p.waitUntilExit()
                    #expect(p.terminationStatus == 0, "\(shell) -n \(name)")
                }
                #expect(FileManager.default.isExecutableFile(atPath: path), "\(name) is not executable")
            }
        }
    }
}
