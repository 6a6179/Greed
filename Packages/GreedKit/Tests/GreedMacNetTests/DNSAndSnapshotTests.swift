import Darwin
import Foundation
import GreedHelperProtocol
import Testing

@testable import GreedMacNet

/// A UDP "DNS server" on loopback that answers every A query with one record.
private final class FakeDNSServer: @unchecked Sendable {
    let fd: Int32
    let port: UInt16
    private let stop = Guarded<Bool>(false)
    /// Signalled when the loop has closed the socket, which only the loop thread does.
    private let finished = DispatchSemaphore(value: 0)
    private let received = Guarded<Int>(0)
    private let dropFirst: Int
    private let answer: [UInt8]
    private let wrongIDFirst: Bool

    init(answer: [UInt8] = [198, 19, 0, 7], dropFirst: Int = 0, wrongIDFirst: Bool = false) throws {
        self.answer = answer
        self.dropFirst = dropFirst
        self.wrongIDFirst = wrongIDFirst
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        guard s >= 0 else { throw TestFailure("socket") }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        inet_pton(AF_INET, "127.0.0.1", &a.sin_addr)
        let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard rc == 0 else {
            close(s)
            throw TestFailure("bind")
        }
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &length) } }
        fd = s
        port = UInt16(bigEndian: bound.sin_port)
        var tv = timeval(tv_sec: 0, tv_usec: 100_000)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let me = self
        Thread.detachNewThread { me.loop() }
    }

    var queries: Int { received.with { $0 } }

    func shutdown() {
        stop.with { $0 = true }
        _ = finished.wait(timeout: .now() + 2)
    }

    private func loop() {
        defer {
            close(fd)
            finished.signal()
        }
        while !stop.with({ $0 }) {
            var buffer = [UInt8](repeating: 0, count: 512)
            var peer = sockaddr_in()
            var plen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &peer) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &plen) }
            }
            guard n >= 12 else { continue }
            let count = received.with { $0 += 1; return $0 }
            if count <= dropFirst { continue }
            let query = Array(buffer[0..<n])
            if wrongIDFirst && count == dropFirst + 1 {
                var wrong = reply(to: query)
                wrong[0] ^= 0xFF
                send(wrong, to: peer)
            }
            send(reply(to: query), to: peer)
        }
    }

    private func reply(to query: [UInt8]) -> [UInt8] {
        var out = Array(query[0..<2]) + [0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0] + Array(query[12...])
        out += [0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 1, 0, 4] + answer
        return out
    }

    private func send(_ bytes: [UInt8], to address: sockaddr_in) {
        var peer = address
        _ = withUnsafePointer(to: &peer) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }
}

extension MacNetTests {
    @Suite struct DNSProbeTests {
        @Test func queryIsAWellFormedARecordRequest() {
            let q = DNSMessage.buildQuery(id: 0x1234)
            #expect(Array(q[0..<2]) == [0x12, 0x34])
            #expect(Array(q[2..<4]) == [0x01, 0x00], "recursion desired")
            #expect(Array(q[4..<6]) == [0, 1])
            #expect(q.suffix(4) == [0, 1, 0, 1], "type A, class IN")
            #expect(q[12] == 5, "first label is 'probe'")
            #expect(String(decoding: q[13..<18], as: UTF8.self) == "probe")
        }

        @Test func parsesTheFirstARecordWithACompressedName() {
            let reply: [UInt8] = [0x12, 0x34, 0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0, 1, 0x61, 0, 0, 1, 0, 1, 0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 1, 0, 4, 198, 19, 4, 9]
            #expect(DNSMessage.firstARecord(in: reply, id: 0x1234) == "198.19.4.9")
        }

        @Test func skipsNonARecordsAndRejectsBadReplies() {
            // CNAME then A.
            let cname: [UInt8] = [0xC0, 0x0C, 0, 5, 0, 1, 0, 0, 0, 1, 0, 2, 0xC0, 0x0C]
            let a: [UInt8] = [0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 1, 0, 4, 1, 2, 3, 4]
            let head: [UInt8] = [0xAB, 0xCD, 0x81, 0x80, 0, 1, 0, 2, 0, 0, 0, 0, 1, 0x61, 0, 0, 1, 0, 1]
            #expect(DNSMessage.firstARecord(in: head + cname + a, id: 0xABCD) == "1.2.3.4")
            #expect(DNSMessage.firstARecord(in: head + cname + a, id: 0xABCE) == nil, "wrong id")
            var nx = head + a
            nx[3] = 0x83
            #expect(DNSMessage.firstARecord(in: nx, id: 0xABCD) == nil, "NXDOMAIN")
            var query = head + a
            query[2] = 0x01
            #expect(DNSMessage.firstARecord(in: query, id: 0xABCD) == nil, "not a response")
            #expect(DNSMessage.firstARecord(in: Array((head + a).dropLast(3)), id: 0xABCD) == nil, "truncated")
            #expect(DNSMessage.firstARecord(in: [1, 2, 3], id: 1) == nil)
            var noAnswers = head
            noAnswers[7] = 0
            #expect(DNSMessage.firstARecord(in: noAnswers, id: 0xABCD) == nil)
        }

        @Test func probeGetsTheAnswerFromAServer() throws {
            let server = try FakeDNSServer()
            defer { server.shutdown() }
            #expect(try UDPDNSProbe(port: server.port).queryFakeIP(server: "127.0.0.1", timeout: 2) == "198.19.0.7")
        }

        @Test func probeAsksAgainWhenTheFirstPacketIsLost() throws {
            let server = try FakeDNSServer(dropFirst: 2)
            defer { server.shutdown() }
            #expect(try UDPDNSProbe(port: server.port).queryFakeIP(server: "127.0.0.1", timeout: 3) == "198.19.0.7")
            #expect(server.queries >= 3)
        }

        @Test func probeIgnoresAReplyWithTheWrongID() throws {
            let server = try FakeDNSServer(answer: [198, 19, 9, 9], wrongIDFirst: true)
            defer { server.shutdown() }
            #expect(try UDPDNSProbe(port: server.port).queryFakeIP(server: "127.0.0.1", timeout: 2) == "198.19.9.9")
        }

        @Test func probeTimesOutWhenNobodyAnswers() throws {
            let server = try FakeDNSServer(dropFirst: 1000)
            defer { server.shutdown() }
            let started = Date()
            #expect(throws: BackendError.self) { try UDPDNSProbe(port: server.port).queryFakeIP(server: "127.0.0.1", timeout: 0.8) }
            #expect(Date().timeIntervalSince(started) < 3)
        }

        @Test func probeRejectsABadServerAddress() {
            #expect(throws: BackendError.self) { try UDPDNSProbe().queryFakeIP(server: "not-an-ip", timeout: 0.2) }
        }
    }

    @Suite struct SnapshotTests {
        func capture(_ fakes: FakeBackendSet) throws -> NetSnapshot {
            try NetSnapshot.capture(commands: fakes.commands, store: fakes.store)
        }

        @Test func identicalNetworksDiffToNothing() throws {
            let fakes = FakeBackendSet()
            let a = try capture(fakes)
            let b = try capture(fakes)
            #expect(NetSnapshot.diff(before: a, after: b).isEmpty)
        }

        @Test func aLeftoverTunnelShowsUpAsDifferences() throws {
            let fakes = FakeBackendSet()
            let before = try capture(fakes)
            fakes.commands.setResponse(CommandPolicy.netstat, ["-rn", "-f", "inet"], CommandResult(stdout: """
                Internet:
                Destination Gateway Flags Netif Expire
                default 192.168.1.1 UGScg en0
                0/1 link#9 UCS utun9
                127 127.0.0.1 UCS lo0

                """))
            fakes.commands.setResponse(CommandPolicy.scutil, ["--proxy"], CommandResult(stdout: "HTTPEnable : 1\nHTTPProxy : 127.0.0.1\n"))
            fakes.store.seed("State:/Network/Service/LEFT/IPv4", .dict(["GreedSession": .string("B:1")]))
            let after = try capture(fakes)
            let diff = NetSnapshot.diff(before: before, after: after)
            #expect(diff.contains("system proxy settings changed"))
            #expect(diff.contains { $0.hasPrefix("route added:") && $0.contains("utun9") })
            #expect(diff.contains { $0.contains("State:/Network/Service/LEFT/IPv4") })
            #expect(diff.contains { $0.hasPrefix("route removed:") && $0.contains("192.168.1.1") } == false, "unchanged routes are not reported")
        }

        @Test func volatileColumnsAreNotDifferences() throws {
            let fakes = FakeBackendSet()
            fakes.commands.setResponse(CommandPolicy.netstat, ["-rn", "-f", "inet"], CommandResult(stdout: """
                Internet:
                Destination Gateway Flags Netif Expire
                default 10.0.0.1 UGScg en0
                10.0.0.7 aa:bb:cc:dd:ee:ff UHLWIi en0 1137
                17.57.144.11 link#51 UHWIig utun29 3

                """))
            let a = try capture(fakes)
            fakes.commands.setResponse(CommandPolicy.netstat, ["-rn", "-f", "inet"], CommandResult(stdout: """
                Internet:
                Destination Gateway Flags Netif Expire
                default 10.0.0.1 UGScg en0
                10.0.0.7 11:22:33:44:55:66 UHLWIi en0 90
                17.57.144.11 link#51 UHWIig utun29 1

                """))
            #expect(NetSnapshot.diff(before: a, after: try capture(fakes)).isEmpty)
        }

        @Test func theRealReadOnlyCaptureWorksOnThisMac() throws {
            let store = try SCDynamicStoreBackend(name: "greed.test.readonly")
            let snapshot = try NetSnapshot.capture(commands: ProcessCommandRunner(scope: .readOnly), store: store)
            #expect(snapshot.routes.isEmpty == false)
            #expect(snapshot.proxy.isEmpty == false)
            #expect(NetSnapshot.diff(before: snapshot, after: snapshot).isEmpty)
        }
    }
}
