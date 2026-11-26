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
            limits.lanAuthDeadline = 0.3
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

        // MARK: Admission and LAN auth

        private static let lanPeer = GreedProtocol.IPAddress(string: "192.168.1.50")!
        private static let publicPeer = GreedProtocol.IPAddress(string: "8.8.8.8")!

        @Test func publicPeersAreAlwaysRefusedEvenWithOpenLAN() async throws {
            var sec = SecurityConfig.simulatorDefault
            sec.lanAccess = .open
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

        @Test func lanPeersAreRefusedWhenLanAccessIsOff() async throws {
            let h = try await makeHarness(peer: { _ in Self.lanPeer })
            defer { Task { await h.stop() } }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            let (data, end) = await c.readAll(timeout: 3)
            #expect(data.isEmpty)
            #expect(end != .timeout)
            let snap = await h.eventually { $0.refusedByReason["lanAccessOff"] != nil }
            #expect(snap.refusedByReason["lanAccessOff"] == 1)
        }

        private func authedHarness(origin: LocalOrigin?, token: AuthToken, deadline: Double = 2, limits base: ProxyLimits = .fast) async throws -> Harness {
            var sec = SecurityConfig.simulatorDefault
            sec.lanAccess = .authenticated
            var limits = base
            limits.lanAuthDeadline = deadline
            return try await makeHarness(security: sec, limits: limits, exempt: origin.map { [$0.port] } ?? [], peer: { _ in Self.lanPeer }, token: token, instanceID: "inst-1")
        }

        @Test func lanAuthHappyPathThenNormalProxying() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let token = AuthToken.generate()
            let h = try await authedHarness(origin: origin, token: token)
            defer { Task { await h.stop() } }

            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            let (challenge, _) = await c.receive(exactly: Wire.Auth.magic.count + Wire.Auth.nonceLength)
            #expect(Array(challenge.prefix(5)) == Wire.Auth.magic)
            let nonce = Array(challenge.dropFirst(5))
            let response = LANAuth.response(token: token, nonce: nonce, instanceID: "inst-1")
            // Pipelined: the response and the SOCKS greeting in one write, so the auth server's residual is exercised.
            try await c.send(response + [5, 1, 0])
            #expect(Array(await c.receive(exactly: 2).0) == [5, 0])
            try await c.send(socks5Request(.ipv4([127, 0, 0, 1]), port: origin.port))
            #expect(Array(await c.receive(exactly: 10).0.prefix(2)) == [5, 0])
            try await c.send("lan")
            #expect(String(decoding: await c.receive(exactly: 3).0, as: UTF8.self) == "lan")
        }

        @Test func lanAuthRejectsWrongResponsesWrongInstanceAndReplay() async throws {
            let token = AuthToken.generate()
            let h = try await authedHarness(origin: nil, token: token)
            defer { Task { await h.stop() } }

            // Wrong token.
            let a = try await RawClient.connect(port: h.port)
            let (ch1, _) = await a.receive(exactly: 21)
            try await a.send(LANAuth.response(token: .generate(), nonce: Array(ch1.dropFirst(5)), instanceID: "inst-1"))
            let r1 = await a.readAll(timeout: 3)
            #expect(r1.data.isEmpty && r1.end != .timeout)
            a.close()

            // Right token, wrong instance ID.
            let b = try await RawClient.connect(port: h.port)
            let (ch2, _) = await b.receive(exactly: 21)
            try await b.send(LANAuth.response(token: token, nonce: Array(ch2.dropFirst(5)), instanceID: "other"))
            let r2 = await b.readAll(timeout: 3)
            #expect(r2.data.isEmpty && r2.end != .timeout)
            b.close()

            // A valid response captured from one connection is useless on the next (fresh nonce).
            let c = try await RawClient.connect(port: h.port)
            let (ch3, _) = await c.receive(exactly: 21)
            let valid = LANAuth.response(token: token, nonce: Array(ch3.dropFirst(5)), instanceID: "inst-1")
            c.close()
            let d = try await RawClient.connect(port: h.port)
            let (ch4, _) = await d.receive(exactly: 21)
            #expect(Array(ch3) != Array(ch4))
            try await d.send(valid)
            let r4 = await d.readAll(timeout: 3)
            #expect(r4.data.isEmpty && r4.end != .timeout)
            d.close()

            // A client that skips auth and speaks SOCKS5 is cut off (its bytes are read as a failed response).
            let e = try await RawClient.connect(port: h.port)
            _ = await e.receive(exactly: 21)
            try await e.send([UInt8](repeating: 5, count: 40))
            let r5 = await e.readAll(timeout: 3)
            #expect(r5.end != .timeout)
            e.close()

            let snap = await h.eventually { $0.refusedByReason["lanAuthFailed"] == 4 }
            #expect(snap.refusedByReason["lanAuthFailed"] == 4)
            #expect(snap.sessions.active == 0)
        }

        @Test func lanAuthDeadlineClosesAClientThatNeverAnswers() async throws {
            let h = try await authedHarness(origin: nil, token: .generate(), deadline: 0.3)
            defer { Task { await h.stop() } }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            _ = await c.receive(exactly: 21)
            let r = await c.readAll(timeout: 3)
            #expect(r.end != .timeout)
            let snap = await h.snapshot()
            #expect(snap.refusedByReason["lanAuthTimeout"] == 1)
        }

        @Test func authenticatedModeWithoutATokenRefusesLanPeers() async throws {
            var sec = SecurityConfig.simulatorDefault
            sec.lanAccess = .authenticated
            let h = try await makeHarness(security: sec, peer: { _ in Self.lanPeer }, token: nil)
            defer { Task { await h.stop() } }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            let r = await c.readAll(timeout: 3)
            #expect(r.data.isEmpty && r.end != .timeout)
        }

        @Test func openLanSkipsTheChallengeAndLapses() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            var sec = SecurityConfig.simulatorDefault
            sec.lanAccess = .open
            var limits = ProxyLimits.fast
            limits.openLanLifetime = 0.5
            let h = try await makeHarness(security: sec, limits: limits, exempt: [origin.port], peer: { _ in Self.lanPeer })
            defer { Task { await h.stop() } }

            let c = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            try await c.send("o")
            #expect(String(decoding: await c.receive(exactly: 1).0, as: UTF8.self) == "o")
            let snap = await h.snapshot()
            #expect(snap.openLanSecondsRemaining != nil)

            // Lapse: the mode drops to off, LAN sessions are closed and the phone UI is told.
            let lapsed = await h.eventually(timeout: 5) { $0.security.lanAccess == .off }
            #expect(lapsed.security.lanAccess == .off)
            #expect(lapsed.openLanSecondsRemaining == nil)
            #expect(await c.readAll(timeout: 3).end != .timeout)
            c.close()
            let refused = try await RawClient.connect(port: h.port)
            #expect(await refused.readAll(timeout: 3).end != .timeout)
            refused.close()
        }

        @Test func nonLoopbackSessionsHaveTheirOwnSmallerCap() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            var sec = SecurityConfig.simulatorDefault
            sec.lanAccess = .open
            var limits = ProxyLimits.fast
            limits.nonLoopbackSessionCap = 2
            let lan = PeerSwitch()
            let h = try await makeHarness(security: sec, limits: limits, exempt: [origin.port], peer: { lan.apply($0) })
            defer { Task { await h.stop() } }

            lan.value = true
            let a = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            let b = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            let c = try await RawClient.connect(port: h.port)
            try await c.send([5, 1, 0])
            _ = await c.receive(exactly: 2)
            try await c.send(socks5Request(.ipv4([127, 0, 0, 1]), port: origin.port))
            #expect(Array(await c.receive(exactly: 10).0.prefix(2)) == [5, 1])
            c.close()

            // A loopback peer still gets in while the LAN allowance is exhausted.
            lan.value = false
            let usb = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            usb.close()
            a.close()
            b.close()
        }

        // MARK: The paired Mac and the caps

        /// Connects as a LAN peer and answers the challenge, leaving the client at the start of the proxy handshake.
        private func lanClient(_ h: Harness, token: AuthToken) async throws -> RawClient {
            let c = try await RawClient.connect(port: h.port)
            let (challenge, _) = await c.receive(exactly: Wire.Auth.magic.count + Wire.Auth.nonceLength)
            try await c.send(LANAuth.response(token: token, nonce: Array(challenge.dropFirst(Wire.Auth.magic.count)), instanceID: "inst-1"))
            return c
        }

        private func lanTunnel(_ h: Harness, token: AuthToken, port: UInt16) async throws -> RawClient {
            let c = try await lanClient(h, token: token)
            try await c.send([5, 1, 0])
            guard Array(await c.receive(exactly: 2).0) == [5, 0] else { throw TestFailure("LAN greeting refused") }
            try await c.send(socks5Request(.ipv4([127, 0, 0, 1]), port: port))
            guard Array(await c.receive(exactly: 10).0.prefix(2)) == [5, 0] else { throw TestFailure("LAN tunnel refused") }
            return c
        }

        /// Sends a SOCKS5 CONNECT as an already authenticated LAN peer and returns the reply's first two bytes.
        private func lanConnectReply(_ h: Harness, token: AuthToken, port: UInt16) async throws -> [UInt8] {
            let c = try await lanClient(h, token: token)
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

        @Test func anAuthenticatedLanPeerIsNotHeldToTheOpenLanCap() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let token = AuthToken.generate()
            let h = try await authedHarness(origin: origin, token: token)
            defer { Task { await h.stop() } }
            let past = Wire.Limits.nonLoopbackSessionCap + 8

            var held: [RawClient] = []
            for _ in 0..<past { held.append(try await lanTunnel(h, token: token, port: origin.port)) }
            let snap = await h.eventually { $0.sessions.active == past }
            #expect(snap.sessions.active == past)
            #expect(snap.refusedByReason.isEmpty)
            held.forEach { $0.close() }
        }

        @Test func anAuthenticatedLanPeerIsHeldToTheMainCapAlone() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let token = AuthToken.generate()
            var limits = ProxyLimits.fast
            limits.sessionCap = 5
            limits.nonLoopbackSessionCap = 2
            let h = try await authedHarness(origin: origin, token: token, limits: limits)
            defer { Task { await h.stop() } }

            var held: [RawClient] = []
            for _ in 0..<5 { held.append(try await lanTunnel(h, token: token, port: origin.port)) }
            #expect(try await lanConnectReply(h, token: token, port: origin.port) == [5, 1])
            let snap = await h.snapshot()
            #expect(snap.sessions.active == 5)
            #expect(snap.refusedByReason == ["overCapacity": 1])
            held.forEach { $0.close() }
        }

        @Test func openLanRefusesTheSixtyFifthSession() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            var sec = SecurityConfig.simulatorDefault
            sec.lanAccess = .open
            let h = try await makeHarness(security: sec, exempt: [origin.port], peer: { _ in Self.lanPeer })
            defer { Task { await h.stop() } }
            let cap = Wire.Limits.nonLoopbackSessionCap

            var held: [RawClient] = []
            for _ in 0..<cap { held.append(try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)) }
            let over = try await RawClient.connect(port: h.port)
            try await over.send([5, 1, 0])
            _ = await over.receive(exactly: 2)
            try await over.send(socks5Request(.ipv4([127, 0, 0, 1]), port: origin.port))
            #expect(Array(await over.receive(exactly: 10).0.prefix(2)) == [5, 1])
            over.close()
            let snap = await h.snapshot()
            #expect(snap.sessions.active == cap)
            #expect(snap.refusedByReason == ["overCapacity": 1])
            held.forEach { $0.close() }
        }

        @Test func unauthenticatedConnectionsCannotUseUpTheMainCap() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            var sec = SecurityConfig.simulatorDefault
            sec.lanAccess = .authenticated
            var limits = ProxyLimits.fast
            limits.sessionCap = 6
            limits.nonLoopbackSessionCap = 2
            limits.lanAuthDeadline = 30
            let lan = PeerSwitch()
            let h = try await makeHarness(security: sec, limits: limits, exempt: [origin.port], peer: { lan.apply($0) }, token: .generate(), instanceID: "inst-1")
            defer { Task { await h.stop() } }

            // Five LAN connections that take the challenge and never answer: two are admitted, the rest are held to be refused.
            lan.value = true
            var silent: [RawClient] = []
            for _ in 0..<5 {
                let c = try await RawClient.connect(port: h.port)
                _ = await c.receive(exactly: Wire.Auth.magic.count + Wire.Auth.nonceLength)
                silent.append(c)
            }
            var snap = await h.eventually { $0.sessions.active == 2 && $0.refusedByReason["overCapacity"] == 3 }
            #expect(snap.sessions.active == 2)
            #expect(snap.refusedByReason == ["overCapacity": 3])

            // Everything else of the main cap is still there for USB.
            lan.value = false
            var usb: [RawClient] = []
            for _ in 0..<4 { usb.append(try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)) }
            snap = await h.snapshot()
            #expect(snap.sessions.active == 6)
            silent.forEach { $0.close() }
            usb.forEach { $0.close() }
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

        @Test func aStatusRequestIsAnsweredToAnAuthenticatedLanPeerWhileTheProxyCapIsFull() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let token = AuthToken.generate()
            var limits = ProxyLimits.fast
            limits.sessionCap = 2
            let h = try await authedHarness(origin: origin, token: token, limits: limits)
            defer { Task { await h.stop() } }

            var held: [RawClient] = []
            for _ in 0..<2 { held.append(try await lanTunnel(h, token: token, port: origin.port)) }

            let c = try await lanClient(h, token: token)
            try await c.send(controlRequest("GET", "/greed/v1/status"))
            let sessions = try statusSessions(await c.readAll(limit: 4 << 20, timeout: 10).data)
            c.close()
            #expect(sessions["active"] as? Int == 2)
            var snap = await h.snapshot()
            #expect(snap.refusedByReason.isEmpty)

            #expect(try await lanConnectReply(h, token: token, port: origin.port) == [5, 1])
            let ping = try await lanClient(h, token: token)
            try await ping.send(controlRequest("GET", "/greed/v1/ping"))
            #expect(httpStatus(await ping.readAll(timeout: 10).data) == 200)
            ping.close()
            snap = await h.snapshot()
            #expect(snap.refusedByReason == ["overCapacity": 1])
            held.forEach { $0.close() }
        }

        @Test func anOverCapacityConnectionThatFailsTheChallengeIsStillCountedOnce() async throws {
            var limits = ProxyLimits.fast
            limits.sessionCap = 0
            let h = try await authedHarness(origin: nil, token: .generate(), limits: limits)
            defer { Task { await h.stop() } }
            let c = try await lanClient(h, token: .generate())   // answers with the wrong token
            let r = await c.readAll(timeout: 5)
            #expect(r.end != .timeout)
            c.close()
            let snap = await h.eventually { $0.refusedByReason["overCapacity"] != nil }
            #expect(snap.refusedByReason == ["overCapacity": 1])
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
