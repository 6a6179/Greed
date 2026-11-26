import Foundation
import GreedProtocol
import GreedProxy
import GreedSupport
import GreedTestSupport
import Network
import Synchronization
import Testing

/// Regressions for the review findings on the proxy engine.
extension ProxyTests {
    @Suite struct ReviewFixes {
        private static let lanPeer = GreedProtocol.IPAddress(string: "192.168.1.50")!

        private func lanTunnel(_ h: Harness, token: AuthToken, origin: LocalOrigin) async throws -> RawClient {
            let c = try await RawClient.connect(port: h.port)
            let (challenge, _) = await c.receive(exactly: Wire.Auth.magic.count + Wire.Auth.nonceLength)
            try await c.send(LANAuth.response(token: token, nonce: Array(challenge.dropFirst(5)), instanceID: "inst-1") + [5, 1, 0])
            _ = await c.receive(exactly: 2)
            try await c.send(socks5Request(.ipv4([127, 0, 0, 1]), port: origin.port))
            #expect(Array(await c.receive(exactly: 10).0.prefix(2)) == [5, 0])
            return c
        }

        @Test func rotatingTheTokenClosesLanSessionsButNotLoopbackOnes() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let token = AuthToken.generate()
            var sec = SecurityConfig.simulatorDefault
            sec.lanAccess = .authenticated
            let lan = PeerSwitch()
            let h = try await makeHarness(security: sec, exempt: [origin.port], peer: { lan.apply($0) }, token: token, instanceID: "inst-1")
            defer { Task { await h.stop() } }

            lan.value = true
            let lanClient = try await lanTunnel(h, token: token, origin: origin)
            lan.value = false
            let usb = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            try await lanClient.send("a")
            #expect(String(decoding: await lanClient.receive(exactly: 1).0, as: UTF8.self) == "a")

            await h.engine.update(ProxyConfiguration(
                port: h.port, lab: .simulatorDefault, security: sec, instanceID: "inst-1", token: .generate(), limits: .fast
            ))
            #expect(await lanClient.readAll(timeout: 5).end != .timeout, "the LAN session authenticated with the old token must be cut")
            try await usb.send("b")
            #expect(String(decoding: await usb.receive(exactly: 1).0, as: UTF8.self) == "b")
            lanClient.close()
            usb.close()
        }

        @Test func startingAfterALongIdleReportsNoSuspension() async throws {
            let clock = ManualHeartbeatClock()
            let h = try await makeHarness(heartbeatClock: clock, beforeStart: { clock.advance(awake: .seconds(300)) })
            defer { Task { await h.stop() } }
            try await Task.sleep(for: .milliseconds(400))   // several 50 ms ticks
            let snap = await h.snapshot()
            #expect(snap.suspensionCount == 0)
            #expect(snap.listener.restarts == 0)

            await h.engine.stop()
            clock.advance(awake: .seconds(300))
            try await h.engine.start(ProxyConfiguration(port: 0, lab: .simulatorDefault, security: .simulatorDefault, instanceID: "x", limits: .fast))
            try await Task.sleep(for: .milliseconds(400))
            let again = await h.snapshot()
            #expect(again.suspensionCount == 0)
            #expect(again.listener.restarts == 0)
        }

        @Test func theSelfProbeDoesNotRebuildAListenerThatIsOnlyAtCapacity() async throws {
            var limits = ProxyLimits.fast
            limits.sessionCap = 1
            let h = try await makeHarness(limits: limits)
            defer { Task { await h.stop() } }
            // One silent client fills the loopback cap, so the probe is answered with a refusal.
            let holder = try await RawClient.connect(port: h.port)
            defer { holder.close() }
            _ = await h.eventually { $0.sessions.active == 1 }
            await h.engine.noteAppBecameActive()
            try await Task.sleep(for: .milliseconds(1500))
            let snap = await h.snapshot()
            #expect(snap.listener.restarts == 0)
            #expect(snap.listener.state == .ready)
        }

        @Test func theCarrierPrefixIsLearnedWithoutAnyIPv4LiteralBeingProxied() async throws {
            let prefix = NAT64Prefix(GreedProtocol.IPv6Address(string: "2a00:1450:4000::")!, length: 96)!
            let answers = NAT64Discovery.wellKnownIPv4.map { prefix.synthesize($0) }
            let cellular = CellularPathSnapshot(
                status: CellularStatus(status: .satisfied, interfaceName: "pdp_ip0", supportsIPv4: false, supportsIPv6: true),
                interfaceIndex: 7
            )
            let h = try await makeHarness(cellular: FixedCellularSource(snapshot: cellular), nat64: FixedNAT64Source(answers: answers))
            defer { Task { await h.stop() } }
            let snap = await h.eventually { !$0.learnedNAT64Prefixes.isEmpty }
            #expect(snap.learnedNAT64Prefixes == ["2a00:1450:4000::/96"])
        }
    }
}
