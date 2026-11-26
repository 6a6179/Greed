import Darwin
import Foundation
import GreedMacNet
import Testing

@testable import GreedLink

private func snapshot(
    proxy: String = "HTTPEnable : 0", dns: String = "resolver #1\nnameserver[0] : 1.1.1.1",
    routes: [String] = ["inet default 192.168.1.1 UGScg en0", "inet 192.168.1/24 link#14 UCS en0"], keys: [String] = []
) -> NetStateSnapshot {
    NetStateSnapshot(proxy: proxy, dns: dns, routes: routes, greedKeys: keys)
}

extension LinkTests {
    @Suite struct VerifyCleanTests {
        @Test func identicalCapturesAreClean() {
            let r = VerifyClean.compare(before: snapshot(), after: snapshot())
            #expect(r.isClean && r.differences.isEmpty)
        }

        @Test func everyKindOfLeftoverIsNamed() {
            let after = snapshot(
                proxy: "HTTPEnable : 1\nHTTPProxy : 127.0.0.1", dns: "resolver #1\nnameserver[0] : 198.18.0.2",
                routes: ["inet default 192.168.1.1 UGScg en0", "inet 0/1 198.18.0.1 UGSc utun9"],
                keys: ["State:/Network/Service/ABC/IPv4"]
            )
            let r = VerifyClean.compare(before: snapshot(), after: after)
            #expect(!r.isClean)
            #expect(r.differences.contains("system proxy settings changed"))
            #expect(r.differences.contains("DNS resolver configuration changed"))
            #expect(r.differences.contains("route added: inet 0/1 198.18.0.1 UGSc utun9"))
            #expect(r.differences.contains("route removed: inet 192.168.1/24 link#14 UCS en0"))
            #expect(r.differences.contains("Greed dynamic-store key present: State:/Network/Service/ABC/IPv4"))
        }

        @Test func aRouteThatCameBackIsNotADifference() {
            let a = snapshot(routes: ["x", "y"])
            let b = snapshot(routes: ["y", "x"])
            #expect(VerifyClean.compare(before: a, after: b).isClean)
        }

        @Test func captureThroughFakesSeesOnlyGreedMarkedKeys() throws {
            let log = OperationLog()
            let store = FakeDynamicStore(log: log)
            store.seed("State:/Network/Service/OURS/IPv4", .dict(["GreedSession": .string("boot:1"), "InterfaceName": .string("utun9")]))
            store.seed("State:/Network/Service/THEIRS/IPv4", .dict(["InterfaceName": .string("en0")]))
            let snap = try VerifyClean.capture(commands: FakeCommandRunner(log: log), store: store)
            #expect(snap.greedKeys == ["State:/Network/Service/OURS/IPv4"])
        }

        @Test func aSnapshotFileIsPrivateAndRoundTrips() throws {
            let dir = try temporaryDirectory("verify")
            defer { try? FileManager.default.removeItem(at: dir) }
            let path = dir.appendingPathComponent("before.json").path
            let original = snapshot(keys: ["k"])
            try VerifyClean.write(original, to: path)
            var info = stat()
            stat(path, &info)
            #expect(info.st_mode & 0o777 == 0o600)
            let loaded = try VerifyClean.read(from: path)
            #expect(loaded.proxy == original.proxy && loaded.routes == original.routes && loaded.greedKeys == ["k"])
            // Overwriting keeps the mode.
            try VerifyClean.write(snapshot(), to: path)
            stat(path, &info)
            #expect(info.st_mode & 0o777 == 0o600)
        }

        @Test func writingThroughASymlinkIsRefused() throws {
            let dir = try temporaryDirectory("verify")
            defer { try? FileManager.default.removeItem(at: dir) }
            let target = dir.appendingPathComponent("target.json").path
            let link = dir.appendingPathComponent("link.json").path
            symlink(target, link)
            #expect(throws: (any Error).self) { try VerifyClean.write(snapshot(), to: link) }
            #expect(!FileManager.default.fileExists(atPath: target))
        }

        @Test func theRealMacCanBeCapturedReadOnlyAsAnOrdinaryUser() throws {
            // Greed may be running on the Mac that runs the tests, so its own keys may be there. What this checks is that an
            // ordinary user can read the real state at all, and that whatever counts as Greed's is a network key.
            let snap = try VerifyClean.capture()
            #expect(snap.greedKeys.allSatisfy { $0.hasPrefix("State:/Network/") }, "unexpected Greed keys: \(snap.greedKeys)")
            #expect(!snap.dns.isEmpty)
        }
    }
}
