import Foundation
import GreedProtocol
import GreedProxy
import GreedSupport
import GreedTestSupport
import Network
import Synchronization
import Testing

extension ProxyTests {
    @Suite struct Policy {
        // MARK: Target guard

        private func socksReply(_ h: Harness, _ target: SocksTarget, port: UInt16 = 9) async throws -> [UInt8] {
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            try await c.send([5, 1, 0])
            _ = await c.receive(exactly: 2)
            try await c.send(socks5Request(target, port: port))
            let (reply, _) = await c.receive(exactly: 10, timeout: 5)
            return Array(reply)
        }

        @Test func guardRefusesLoopbackPrivateAndFriendsWithREP02() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let h = try await makeHarness()   // no exemption: the guard is fully on
            defer { Task { await h.stop() } }

            let v4: [[UInt8]] = [[127, 0, 0, 1], [10, 1, 2, 3], [172, 16, 0, 1], [192, 168, 1, 1], [169, 254, 1, 1], [100, 64, 0, 1], [198, 18, 0, 1], [0, 0, 0, 0], [224, 0, 0, 1], [240, 0, 0, 1], [255, 255, 255, 255]]
            for a in v4 {
                let reply = try await socksReply(h, .ipv4(a), port: origin.port)
                #expect(reply.prefix(2) == [5, 2], "\(a) -> \(reply)")
            }
            let v6: [[UInt8]] = [
                [UInt8](repeating: 0, count: 15) + [1],                                       // ::1
                [0xfd] + [UInt8](repeating: 0, count: 14) + [1],                              // ULA
                [0xfe, 0x80] + [UInt8](repeating: 0, count: 13) + [1],                        // link-local
                [UInt8](repeating: 0, count: 10) + [0xff, 0xff, 10, 0, 0, 1],                 // ::ffff:10.0.0.1
                [0, 0x64, 0xff, 0x9b] + [UInt8](repeating: 0, count: 8) + [192, 168, 0, 1],   // 64:ff9b::192.168.0.1
            ]
            for a in v6 {
                let reply = try await socksReply(h, .ipv6(a), port: origin.port)
                #expect(reply.prefix(2) == [5, 2], "\(a) -> \(reply)")
            }
            for name in ["localhost", "foo.localhost", "printer.local"] {
                let reply = try await socksReply(h, .domain(name), port: origin.port)
                #expect(reply.prefix(2) == [5, 2], "\(name) -> \(reply)")
            }
            #expect(origin.counters.accepted == 0, "a refused target must never be dialled")
            let snap = await h.snapshot()
            #expect(snap.refusedByReason["targetGuard"] == UInt64(v4.count + v6.count + 3))
        }

        @Test func targetGuardRefusalsAreCountedByAddressClass() async throws {
            let h = try await makeHarness()
            defer { Task { await h.stop() } }
            let targets: [SocksTarget] = [
                .ipv4([127, 0, 0, 1]), .ipv4([10, 1, 2, 3]), .ipv4([192, 168, 1, 1]), .ipv4([169, 254, 1, 1]), .ipv4([224, 0, 0, 1]),
                .ipv4([198, 18, 0, 1]),
                .ipv6([UInt8](repeating: 0, count: 10) + [0xff, 0xff, 10, 0, 0, 1]),   // ::ffff:10.0.0.1
                .domain("printer.local"),
            ]
            for t in targets { _ = try await socksReply(h, t) }
            let snap = await h.snapshot()
            let expected: [String: UInt64] = ["loopback": 1, "privateUse": 3, "linkLocal": 1, "multicast": 1, "benchmarking": 1, "localName": 1]
            #expect(snap.sessions.guardRefusedByClass == expected)
            #expect(snap.sessions.guardRefusedByClass?.values.reduce(0, +) == snap.refusedByReason["targetGuard"])
            // Only closed words ever reach the counts: no host, address or port.
            let allowed = Set(AddressClass.allCases.map(\.rawValue)).union(["localName", "noRemoteAddress"])
            let seen = Set((snap.sessions.guardRefusedByClass ?? [:]).keys)
            #expect(seen.isSubset(of: allowed))
        }

        @Test func snapshotSessionsCarryTheReasonBreakdown() async throws {
            var limits = ProxyLimits.fast
            limits.handshakeDeadline = 0.3
            let h = try await makeHarness(limits: limits)
            defer { Task { await h.stop() } }
            #expect(await h.snapshot().sessions.refusedByReason == nil, "nothing refused: not sent")
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            try await c.send([5])
            _ = await c.readAll(timeout: 5)
            _ = try await socksReply(h, .ipv4([127, 0, 0, 1]))
            let snap = await h.snapshot()
            #expect(snap.sessions.refusedByReason == snap.refusedByReason)
            #expect(snap.sessions.refusedByReason == ["handshakeTimeout": 1, "targetGuard": 1])
            #expect(snap.sessions.refusedByReason?.values.reduce(0, +) == snap.sessions.refused)
        }

        @Test func guardRefusesHttpConnectWith403() async throws {
            let h = try await makeHarness()
            defer { Task { await h.stop() } }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            try await c.send("CONNECT 127.0.0.1:80 HTTP/1.1\r\nHost: 127.0.0.1:80\r\n\r\n")
            let (data, _) = await c.readAll()
            #expect(httpStatus(data) == 403)
        }

        @Test func guardCatchesANameThatResolvesToLoopbackAfterResolution() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            // "sneaky.greed-test" passes the name check; the dialer resolves it to localhost, which only the
            // post-resolution check on the remote endpoint can catch.
            let h = try await makeHarness(dialer: NetworkDialer(hostAliases: ["sneaky.greed-test": "localhost"]))
            defer { Task { await h.stop() } }

            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            try await c.send([5, 1, 0])
            _ = await c.receive(exactly: 2)
            try await c.send(socks5Request(.domain("sneaky.greed-test"), port: origin.port) + Array("secret".utf8))
            let (reply, end) = await c.receive(exactly: 10, timeout: 5)
            #expect(Array(reply.prefix(2)) == [5, 2], "reply \(Array(reply)) end \(String(describing: end))")
            try await Task.sleep(for: .milliseconds(200))
            #expect(origin.counters.bytesReceived == 0, "no payload byte may reach a refused endpoint")
            let snap = await h.snapshot()
            #expect(snap.refusedByReason["targetGuard"] == 1)
            #expect(snap.sessions.guardRefusedByClass == ["loopback": 1], "the post-connect check counts the class it resolved to")
        }

        @Test func guardCanBeDisabledOnlyThroughSecurityConfig() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            var sec = SecurityConfig.simulatorDefault
            sec.targetGuardEnabled = false
            let h = try await makeHarness(security: sec)
            defer { Task { await h.stop() } }
            let c = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            defer { c.close() }
            try await c.send("x")
            #expect(String(decoding: await c.receive(exactly: 1).0, as: UTF8.self) == "x")
        }

        // MARK: Protocol replies

        @Test(arguments: [UInt8(2), 3, 5])
        func unknownSocksCommandGetsREP07(command: UInt8) async throws {
            let h = try await makeHarness()
            defer { Task { await h.stop() } }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            try await c.send([5, 1, 0])
            _ = await c.receive(exactly: 2)
            try await c.send(socks5Request(.ipv4([1, 2, 3, 4]), port: 80, command: command))
            let (reply, _) = await c.receive(exactly: 10)
            #expect(Array(reply.prefix(2)) == [5, 7])
            #expect(await c.readAll(timeout: 3).end != .timeout, "the connection must close")
        }

        @Test func tlsFirstByteAndGarbageAreClosedSilently() async throws {
            let h = try await makeHarness()
            defer { Task { await h.stop() } }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            try await c.send([0x16, 0x03, 0x01, 0x00, 0x10])
            let (data, end) = await c.readAll(timeout: 3)
            #expect(data.isEmpty)
            #expect(end != .timeout)
        }

        @Test func everyConnectFailureMapsToItsReplyOnEveryProtocol() async throws {
            let failures: [ConnectFailure] = [.refused, .networkUnreachable, .hostUnreachable, .timedOut, .dnsFailure, .cellularUnavailable, .general]
            for failure in failures {
                let dialer = ScriptedDialer { _ in .failed(failure, detail: nil) }
                let h = try await makeHarness(dialer: dialer)
                let s5 = try await socksReply(h, .domain("example.com"), port: 80)
                #expect(s5.prefix(2) == [5, failure.socks5Reply.rawValue], "\(failure)")

                let c = try await RawClient.connect(port: h.port)
                try await c.send("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n")
                let (data, _) = await c.readAll(timeout: 5)
                #expect(httpStatus(data) == failure.httpStatus, "\(failure)")
                c.close()

                let s4 = try await RawClient.connect(port: h.port)
                try await s4.send([4, 1, 0, 80, 1, 2, 3, 4, 0])
                let (r4, _) = await s4.receive(exactly: 8)
                #expect(Array(r4.prefix(2)) == [0, 0x5B])
                s4.close()

                let snap = await h.snapshot()
                #expect(snap.dialFailures["\(failure)"] == 3)
                await h.stop()
            }
        }

        @Test func aDialerThatNeverAnswersIsCutAtTheEngineDeadline() async throws {
            var limits = ProxyLimits.fast
            limits.connectTimeout = 0.3
            let h = try await makeHarness(limits: limits, dialer: ScriptedDialer { _ in nil })
            defer { Task { await h.stop() } }
            let reply = try await socksReply(h, .domain("example.com"), port: 80)
            #expect(reply.prefix(2) == [5, ConnectFailure.timedOut.socks5Reply.rawValue])
        }

        @Test func connectErrorMapping() {
            #expect(ConnectErrorMapper.failure(for: .posix(.ECONNREFUSED), unsatisfiedReason: nil) == .refused)
            #expect(ConnectErrorMapper.failure(for: .posix(.ENETUNREACH), unsatisfiedReason: nil) == .networkUnreachable)
            #expect(ConnectErrorMapper.failure(for: .posix(.EHOSTUNREACH), unsatisfiedReason: nil) == .hostUnreachable)
            #expect(ConnectErrorMapper.failure(for: .posix(.ETIMEDOUT), unsatisfiedReason: nil) == .timedOut)
            #expect(ConnectErrorMapper.failure(for: .dns(-65554), unsatisfiedReason: nil) == .dnsFailure)
            #expect(ConnectErrorMapper.failure(for: .posix(.EPERM), unsatisfiedReason: nil) == .general)
            // The unsatisfied reason wins: a waiting connection with Cellular Data off is not "network down".
            #expect(ConnectErrorMapper.failure(for: nil, unsatisfiedReason: .cellularDenied) == .cellularUnavailable)
            #expect(ConnectErrorMapper.failure(for: .posix(.ENETDOWN), unsatisfiedReason: .cellularDenied) == .cellularUnavailable)
            #expect(ConnectErrorMapper.failure(for: nil, unsatisfiedReason: .notAvailable) == .networkUnreachable)
            #expect(ConnectErrorMapper.failure(for: nil, unsatisfiedReason: .wifiDenied) == .networkUnreachable)
            #expect(ConnectFailure.cellularUnavailable.socks5Reply == .networkUnreachable)
            #expect(ConnectFailure.cellularUnavailable.httpStatus == 503)
        }

        // MARK: Caps and deadlines

        @Test func sessionCapRefusesWithAMatchingReplyAndRecovers() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            var limits = ProxyLimits.fast
            limits.sessionCap = 3
            let h = try await makeHarness(limits: limits, exempt: [origin.port])
            defer { Task { await h.stop() } }

            var held: [RawClient] = []
            for _ in 0..<3 { held.append(try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)) }

            let over = try await RawClient.connect(port: h.port)
            try await over.send([5, 1, 0])
            _ = await over.receive(exactly: 2)
            try await over.send(socks5Request(.ipv4([127, 0, 0, 1]), port: origin.port))
            let (reply, _) = await over.receive(exactly: 10)
            #expect(Array(reply.prefix(2)) == [5, 1], "over the cap SOCKS5 gets general failure")
            over.close()

            let http = try await RawClient.connect(port: h.port)
            try await http.send("CONNECT 127.0.0.1:\(origin.port) HTTP/1.1\r\nHost: x\r\n\r\n")
            #expect(httpStatus(await http.readAll(timeout: 3).data) == 503)
            http.close()

            var snap = await h.snapshot()
            #expect(snap.refusedByReason["overCapacity"] == 2)
            #expect(snap.sessions.active == 3)

            held.removeFirst().close()
            _ = await h.eventually { $0.sessions.active == 2 }
            let again = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            again.close()
            held.forEach { $0.close() }
            snap = await h.eventually { $0.sessions.active == 0 }
            #expect(snap.sessions.active == 0)
        }

        @Test func anOverCapacityConnectionIsCountedOnce() async throws {
            var limits = ProxyLimits.fast
            limits.handshakingCap = 1
            limits.handshakeDeadline = 30
            limits.refusingDeadline = 0.3
            let h = try await makeHarness(limits: limits)
            defer { Task { await h.stop() } }
            let held = try await RawClient.connect(port: h.port)   // fills the one handshake slot
            defer { held.close() }
            try await held.send([5])
            _ = await h.eventually { $0.sessions.active == 1 }
            let over = try await RawClient.connect(port: h.port)
            defer { over.close() }
            // Cut off at the short deadline: it was already counted when it arrived.
            let r = await over.readAll(timeout: 5)
            #expect(r.end != .timeout)
            let snap = await h.snapshot()
            #expect(snap.refusedByReason == ["overCapacity": 1])
        }

        @Test func handshakeDeadlineClosesSilentConnections() async throws {
            var limits = ProxyLimits.fast
            limits.handshakeDeadline = 0.4
            let h = try await makeHarness(limits: limits)
            defer { Task { await h.stop() } }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            try await c.send([5])   // a started handshake that never finishes
            let start = Date()
            let (data, end) = await c.readAll(timeout: 5)
            #expect(data.isEmpty)
            #expect(end != .timeout)
            #expect(Date().timeIntervalSince(start) < 3)
            let snap = await h.snapshot()
            #expect(snap.refusedByReason["handshakeTimeout"] == 1)
            #expect(snap.sessions.active == 0)
        }

        @Test func handshakeBufferCapAnswers431() async throws {
            let h = try await makeHarness()
            defer { Task { await h.stop() } }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            try await c.send("GET http://x/ HTTP/1.1\r\nX-Pad: " + String(repeating: "a", count: 20_000))
            #expect(httpStatus(await c.readAll(timeout: 5).data) == 431)
        }

        // MARK: Admission and the LAN

        private static let lanPeer = GreedProtocol.IPAddress(string: "192.168.1.50")!
        private static let publicPeer = GreedProtocol.IPAddress(string: "8.8.8.8")!

        private func lanHarness(
            origin: LocalOrigin?, limits: ProxyLimits = .fast, peer: GreedProtocol.IPAddress = Self.lanPeer,
            joinedWifi: (@Sendable (GreedProtocol.IPAddress, String?, [String]?) -> Bool?)? = nil,
            joinedWifiInputs: (@Sendable (Bool) -> (scope: String?, path: [String]?, interfaces: [NetworkInterface]))? = nil
        ) async throws -> Harness {
            var sec = SecurityConfig.simulatorDefault
            sec.lanAccess = .on
            return try await makeHarness(
                security: sec, limits: limits, exempt: origin.map { [$0.port] } ?? [], peer: { _ in peer },
                joinedWifi: joinedWifi, joinedWifiInputs: joinedWifiInputs
            )
        }

        private static func iface(_ name: String, _ address: String, _ prefix: Int) -> NetworkInterface {
            NetworkInterface(
                name: name, index: 1, flags: [.up, .running], functionalType: .other,
                addresses: [InterfaceAddress(address: GreedProtocol.IPAddress(string: address)!, prefixLength: prefix)]
            )
        }

        /// The real rule, fed a phone with a joined Wi-Fi and a hotspot bridge, and what the connection would say.
        private func admitted(peer: String, scope: String?, path: [String]?) async throws -> Bool {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let inventory = [Self.iface("en0", "192.168.1.20", 24), Self.iface("bridge100", "172.20.10.1", 28)]
            let seen = Mutex<[Bool]>([])
            let h = try await lanHarness(
                origin: origin, peer: GreedProtocol.IPAddress(string: peer)!,
                joinedWifiInputs: { ready in
                    seen.withLock { $0.append(ready) }
                    return (scope, ready ? path : nil, inventory)
                }
            )
            defer { Task { await h.stop() } }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            try await c.send([5, 1, 0])
            let (reply, _) = await c.receive(exactly: 2)
            let ok = Array(reply) == [5, 0]
            #expect(seen.withLock { $0 }.first == false, "at accept there is no path yet")
            if ok {
                #expect(seen.withLock { $0 } == [false, true], "an admitted peer is asked at accept and again at ready")
                #expect(await h.snapshot().refusedByReason.isEmpty)
            } else {
                let snap = await h.eventually { $0.refusedByReason["joinedWifi"] != nil }
                #expect(snap.refusedByReason == ["joinedWifi": 1])
            }
            return ok
        }

        @Test func aLinkLocalPeerScopedToTheBridgeIsAdmittedEvenWhenThePathSaysExactlyEn0() async throws {
            #expect(try await admitted(peer: "fe80::4a1b", scope: "bridge100", path: ["en0"]))
        }

        @Test func aLinkLocalPeerScopedToEn0IsRefusedEvenWhenThePathListsSeveralInterfaces() async throws {
            #expect(try await !admitted(peer: "fe80::4a1b", scope: "en0", path: ["bridge100", "pdp_ip0"]))
        }

        @Test func aLinkLocalPeerWithNoScopeFollowsThePathAtReady() async throws {
            #expect(try await !admitted(peer: "fe80::4a1b", scope: nil, path: ["en0"]))
            #expect(try await admitted(peer: "fe80::4a1b", scope: nil, path: ["en0", "pdp_ip0"]))
        }

        @Test func aPeerInTheBridgesSubnetIsAdmittedEvenWhenThePathSaysExactlyEn0() async throws {
            #expect(try await admitted(peer: "172.20.10.2", scope: nil, path: ["en0"]))
        }

        @Test func aPeerInEn0sSubnetIsRefusedAtAccept() async throws {
            #expect(try await !admitted(peer: "192.168.1.77", scope: nil, path: ["bridge100"]))
        }

        @Test func aRoutedPrivatePeerIsRefusedAtReadyAndOnlyWhenThePathSaysExactlyEn0() async throws {
            #expect(try await !admitted(peer: "10.0.0.7", scope: nil, path: ["en0"]))
            #expect(try await admitted(peer: "10.0.0.7", scope: nil, path: ["bridge100"]))
        }

        @Test func publicPeersAreAlwaysRefusedEvenWithLanAccessOn() async throws {
            var sec = SecurityConfig.simulatorDefault
            sec.lanAccess = .on
            let h = try await makeHarness(security: sec, peer: { _ in Self.publicPeer })
            defer { Task { await h.stop() } }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            try await c.send([5, 1, 0])
            let (data, end) = await c.readAll(timeout: 3)
            #expect(data.isEmpty)
            #expect(end != .timeout)
            let snap = await h.eventually { $0.refusedByReason["nonLocalPeer"] != nil }
            #expect(snap.refusedByReason["nonLocalPeer"] == 1)
            #expect(snap.sessions.total == 0)
        }

        @Test func publicPeersAreRefusedEvenWhenTheJoinedWifiEvidenceSaysNo() async throws {
            var sec = SecurityConfig.simulatorDefault
            sec.lanAccess = .on
            let h = try await makeHarness(security: sec, peer: { _ in Self.publicPeer }, joinedWifi: { _, _, _ in false })
            defer { Task { await h.stop() } }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            #expect(await c.readAll(timeout: 3).end != .timeout)
            let snap = await h.eventually { $0.refusedByReason["nonLocalPeer"] != nil }
            #expect(snap.refusedByReason == ["nonLocalPeer": 1])
        }

        @Test func theJoinedWifiEvidenceIsOnlyGatheredForLanPeers() async throws {
            let calls = Mutex(0)
            var sec = SecurityConfig.simulatorDefault
            sec.lanAccess = .on
            for peer in [Self.publicPeer, GreedProtocol.IPAddress(string: "127.0.0.1")!] {
                let h = try await makeHarness(security: sec, peer: { _ in peer }, joinedWifi: { _, _, _ in calls.withLock { $0 += 1 }; return false })
                let c = try await RawClient.connect(port: h.port)
                _ = await c.readAll(timeout: 1)
                c.close()
                await h.stop()
            }
            #expect(calls.withLock { $0 } == 0, "a cable or public peer must not cost an interface read")
            let h = try await lanHarness(origin: nil, joinedWifi: { _, _, _ in calls.withLock { $0 += 1 }; return false })
            defer { Task { await h.stop() } }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            _ = await c.readAll(timeout: 1)
            #expect(calls.withLock { $0 } > 0)
        }

        @Test func lanPeersAreRefusedWhenLanAccessIsOff() async throws {
            var sec = SecurityConfig.simulatorDefault
            sec.lanAccess = .off
            let h = try await makeHarness(security: sec, peer: { _ in Self.lanPeer })
            defer { Task { await h.stop() } }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            let (data, end) = await c.readAll(timeout: 3)
            #expect(data.isEmpty)
            #expect(end != .timeout)
            let snap = await h.eventually { $0.refusedByReason["lanAccessOff"] != nil }
            #expect(snap.refusedByReason["lanAccessOff"] == 1)
        }

        @Test func aLanPeerIsServedAtOnceWithNoGreetingFromThePhone() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let h = try await lanHarness(origin: origin)
            defer { Task { await h.stop() } }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            // The phone says nothing first: the client's own bytes are the first thing on the wire.
            try await c.send([5, 1, 0])
            #expect(Array(await c.receive(exactly: 2).0) == [5, 0])
            try await c.send(socks5Request(.ipv4([127, 0, 0, 1]), port: origin.port))
            #expect(Array(await c.receive(exactly: 10).0.prefix(2)) == [5, 0])
            try await c.send("lan")
            #expect(String(decoding: await c.receive(exactly: 3).0, as: UTF8.self) == "lan")
        }

        @Test func aPeerOnTheJoinedWifiIsRefusedOnPositiveEvidence() async throws {
            let h = try await lanHarness(origin: nil, joinedWifi: { _, _, _ in true })
            defer { Task { await h.stop() } }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            let (data, end) = await c.readAll(timeout: 3)
            #expect(data.isEmpty)
            #expect(end != .timeout)
            let snap = await h.eventually { $0.refusedByReason["joinedWifi"] != nil }
            #expect(snap.refusedByReason == ["joinedWifi": 1])
            #expect(snap.sessions.active == 0)
        }

        @Test(arguments: [nil, false] as [Bool?])
        func aPeerWithNoEvidenceOfTheJoinedWifiIsAdmitted(evidence: Bool?) async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let h = try await lanHarness(origin: origin, joinedWifi: { _, _, _ in evidence })
            defer { Task { await h.stop() } }
            let c = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            defer { c.close() }
            try await c.send("x")
            #expect(String(decoding: await c.receive(exactly: 1).0, as: UTF8.self) == "x")
            #expect(await h.snapshot().refusedByReason.isEmpty)
        }

        @Test func theJoinedWifiHookSeesThePeerBeforeAndAfterTheConnectionIsReady() async throws {
            let seen = Mutex<[Bool]>([])
            let h = try await lanHarness(origin: nil, joinedWifi: { _, _, names in
                seen.withLock { $0.append(names != nil) }
                return nil
            })
            defer { Task { await h.stop() } }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            try await c.send([5, 1, 0])
            _ = await c.receive(exactly: 2)
            #expect(seen.withLock { $0 }.first == false, "at accept there is no path yet, only the address check")
            #expect(seen.withLock { $0 }.count == 2, "and once ready the path is asked too")
        }

        @Test func aLanPeerIsNotHeldToTheOldSixtyFourSessionCap() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let h = try await lanHarness(origin: origin)
            defer { Task { await h.stop() } }
            let past = 64 + 8

            var held: [RawClient] = []
            for _ in 0..<past { held.append(try await lanTunnel(h, port: origin.port)) }
            let snap = await h.eventually { $0.sessions.active == past }
            #expect(snap.sessions.active == past)
            #expect(snap.refusedByReason.isEmpty)
            held.forEach { $0.close() }
        }

        @Test func aLanPeerIsHeldToTheMainCapAlone() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            var limits = ProxyLimits.fast
            limits.sessionCap = 5
            let h = try await lanHarness(origin: origin, limits: limits)
            defer { Task { await h.stop() } }

            var held: [RawClient] = []
            for _ in 0..<5 { held.append(try await lanTunnel(h, port: origin.port)) }
            #expect(try await lanConnectReply(h, port: origin.port) == [5, 1])
            let snap = await h.snapshot()
            #expect(snap.sessions.active == 5)
            #expect(snap.refusedByReason == ["overCapacity": 1])
            held.forEach { $0.close() }
        }

        private func lanTunnel(_ h: Harness, port: UInt16) async throws -> RawClient {
            let c = try await RawClient.connect(port: h.port)
            try await c.send([5, 1, 0])
            guard Array(await c.receive(exactly: 2).0) == [5, 0] else { throw TestFailure("LAN greeting refused") }
            try await c.send(socks5Request(.ipv4([127, 0, 0, 1]), port: port))
            guard Array(await c.receive(exactly: 10).0.prefix(2)) == [5, 0] else { throw TestFailure("LAN tunnel refused") }
            return c
        }

        /// Sends a SOCKS5 CONNECT as a LAN peer and returns the reply's first two bytes.
        private func lanConnectReply(_ h: Harness, port: UInt16) async throws -> [UInt8] {
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            try await c.send([5, 1, 0])
            _ = await c.receive(exactly: 2)
            try await c.send(socks5Request(.ipv4([127, 0, 0, 1]), port: port))
            return Array(await c.receive(exactly: 10).0.prefix(2))
        }

        private func statusSessions(_ response: Data) throws -> [String: Any] {
            #expect(httpStatus(response) == 200)
            let json = try JSONSerialization.jsonObject(with: httpBody(response)) as? [String: Any]
            return try #require(json?["sessions"] as? [String: Any])
        }

        @Test func aStatusRequestIsAnsweredWhileTheProxyCapIsFull() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            var limits = ProxyLimits.fast
            limits.sessionCap = 2
            let h = try await makeHarness(limits: limits, exempt: [origin.port])
            defer { Task { await h.stop() } }

            var held: [RawClient] = []
            for _ in 0..<2 { held.append(try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)) }

            let sessions = try statusSessions(try await roundTrip(port: h.port, controlRequest("GET", "/greed/v1/status")))
            #expect(sessions["active"] as? Int == 2)
            var snap = await h.snapshot()
            #expect(snap.refusedByReason.isEmpty, "a served control request is not a refusal")
            #expect(snap.sessions.refused == 0)

            // A proxy request over the cap is still refused, once, and a later status shows exactly that.
            let over = try await RawClient.connect(port: h.port)
            try await over.send([5, 1, 0])
            _ = await over.receive(exactly: 2)
            try await over.send(socks5Request(.ipv4([127, 0, 0, 1]), port: origin.port))
            #expect(Array(await over.receive(exactly: 10).0.prefix(2)) == [5, 1])
            over.close()
            let again = try statusSessions(try await roundTrip(port: h.port, controlRequest("GET", "/greed/v1/status")))
            #expect(again["refused"] as? Int == 1)
            snap = await h.snapshot()
            #expect(snap.refusedByReason == ["overCapacity": 1])
            #expect(snap.sessions.active == 2)
            held.forEach { $0.close() }
        }

        @Test func aStatusRequestIsAnsweredToALanPeerWhileTheProxyCapIsFull() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            var limits = ProxyLimits.fast
            limits.sessionCap = 2
            let h = try await lanHarness(origin: origin, limits: limits)
            defer { Task { await h.stop() } }

            var held: [RawClient] = []
            for _ in 0..<2 { held.append(try await lanTunnel(h, port: origin.port)) }

            let c = try await RawClient.connect(port: h.port)
            try await c.send(controlRequest("GET", "/greed/v1/status"))
            let sessions = try statusSessions(await c.readAll(limit: 4 << 20, timeout: 10).data)
            c.close()
            #expect(sessions["active"] as? Int == 2)
            var snap = await h.snapshot()
            #expect(snap.refusedByReason.isEmpty)

            #expect(try await lanConnectReply(h, port: origin.port) == [5, 1])
            let ping = try await RawClient.connect(port: h.port)
            try await ping.send(controlRequest("GET", "/greed/v1/ping"))
            #expect(httpStatus(await ping.readAll(timeout: 10).data) == 200)
            ping.close()
            snap = await h.snapshot()
            #expect(snap.refusedByReason == ["overCapacity": 1])
            held.forEach { $0.close() }
        }
    }
}

final class PeerSwitch: Sendable {
    private let flag = Mutex(false)
    var value: Bool {
        get { flag.withLock { $0 } }
        set { flag.withLock { $0 = newValue } }
    }
    func apply(_ original: GreedProtocol.IPAddress?) -> GreedProtocol.IPAddress? {
        value ? GreedProtocol.IPAddress(string: "192.168.1.50") : original
    }
}
