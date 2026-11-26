import Dispatch
import Foundation
import GreedProtocol
import GreedProxy
import GreedSupport
import Network
import Synchronization
import Testing

/// Delays the NAT64 answer, to stand in for a slow `ipv4only.arpa` lookup.
private struct SlowNAT64Source: NAT64PrefixSource {
    var delay: Double
    var answers: [GreedProtocol.IPv6Address]
    func lookup(interfaceIndex: UInt32, queue: DispatchSerialQueue, completion: @escaping @Sendable ([GreedProtocol.IPv6Address]) -> Void) {
        let a = answers
        queue.asyncAfter(deadline: .now() + delay) { completion(a) }
    }
}

/// Finishes the dial a while after it started.
private struct SlowDialer: Dialer {
    var delay: Double
    var outcome: DialOutcome

    struct Handle: DialHandle { func cancel() {} }

    func dial(_ request: DialRequest, queue: DispatchSerialQueue, completion: @escaping @Sendable (DialOutcome) -> Void) -> any DialHandle {
        let result = outcome
        queue.asyncAfter(deadline: .now() + delay) { completion(result) }
        return Handle()
    }
}

private let v6OnlyCellular = CellularPathSnapshot(
    status: CellularStatus(status: .satisfied, interfaceName: "pdp_ip0", supportsIPv4: false, supportsIPv6: true), interfaceIndex: 7)

private func socksReply(_ h: Harness, _ name: String) async throws -> [UInt8] {
    let c = try await RawClient.connect(port: h.port)
    defer { c.close() }
    try await c.send([5, 1, 0])
    _ = await c.receive(exactly: 2)
    try await c.send(socks5Request(.domain(name), port: 443))
    let (reply, _) = await c.receive(exactly: 10, timeout: 8)
    return Array(reply)
}

extension ProxyTests {
    @Suite struct FinalReviewFixes {
        private func guarded() -> SecurityConfig {
            var sec = SecurityConfig.simulatorDefault
            sec.targetGuardEnabled = true
            return sec
        }

        @Test func aNameThatResolvesToAnUnlearnedCarrierSynthesisOfAPrivateAddressIsRefused() async throws {
            let remote = GreedProtocol.IPAddress(string: "2600:1::a00:1")!
            let dialer = ScriptedDialer { _ in
                .connected(NWConnection(host: "127.0.0.1", port: 9, using: .tcp), DialInfo(remoteAddress: remote, interfaceName: "pdp_ip0", interfaceType: "cellular"))
            }
            let h = try await makeHarness(
                security: guarded(), dialer: dialer, cellular: FixedCellularSource(snapshot: v6OnlyCellular),
                nat64: FixedNAT64Source(answers: []))
            defer { Task { await h.stop() } }
            let reply = try await socksReply(h, "example.com")
            #expect(Array(reply.prefix(2)) == [5, 2], "REP 02: not allowed")
            #expect(await h.snapshot().refusedByReason["targetGuard"] == 1)
        }

        @Test func theWaitForNAT64DiscoveryIsNotTakenOutOfTheDialBudget() async throws {
            var limits = ProxyLimits.fast
            limits.connectTimeout = 1
            // The engine deadline is connectTimeout + 1 = 2 s. Discovery takes 0.8 s, then the dial takes 1.5 s: 2.3 s in
            // all, which only fits if the deadline restarts when the dial does.
            let dialer = SlowDialer(delay: 1.5, outcome: .failed(.refused, detail: nil))
            let h = try await makeHarness(
                security: guarded(), limits: limits, dialer: dialer, cellular: FixedCellularSource(snapshot: v6OnlyCellular),
                nat64: SlowNAT64Source(delay: 0.8, answers: []))
            defer { Task { await h.stop() } }
            let reply = try await socksReply(h, "example.com")
            #expect(Array(reply.prefix(2)) == [5, 5], "the dial's own refusal, not the engine's timeout")
        }
        // MARK: the synthesis suspicion applies to cellular connections only

        private func connectedVia(_ name: String, _ type: String, to address: String) -> ScriptedDialer {
            let remote = GreedProtocol.IPAddress(string: address)!
            return ScriptedDialer { _ in
                .connected(NWConnection(host: "127.0.0.1", port: 9, using: .tcp), DialInfo(remoteAddress: remote, interfaceName: name, interfaceType: type))
            }
        }

        @Test func aNativeAddressOverWifiIsNotRefusedBecauseItsTailLooksPrivate() async throws {
            // No cellular path is reported at all (the simulator, a Wi-Fi-only device): nothing is NAT64 here.
            let h = try await makeHarness(security: guarded(), dialer: connectedVia("en0", "wifi", to: "2600:1::a00:1"))
            defer { Task { await h.stop() } }
            let reply = try await socksReply(h, "example.com")
            #expect(Array(reply.prefix(2)) == [5, 0])
            #expect(await h.snapshot().refusedByReason["targetGuard"] == nil)
        }

        @Test func anUnsatisfiedCellularPathDoesNotArmTheSuspicionEither() async throws {
            let down = CellularPathSnapshot(status: CellularStatus(status: .unsatisfied, interfaceName: "pdp_ip0", supportsIPv4: false, supportsIPv6: false), interfaceIndex: 7)
            let h = try await makeHarness(
                security: guarded(), dialer: connectedVia("en0", "wifi", to: "2600:1::a00:1"), cellular: FixedCellularSource(snapshot: down))
            defer { Task { await h.stop() } }
            #expect(Array(try await socksReply(h, "example.com").prefix(2)) == [5, 0])
        }

        @Test func aWifiConnectionIsNotRefusedEvenWhenCellularIsIPv6Only() async throws {
            let h = try await makeHarness(
                security: guarded(), dialer: connectedVia("en0", "wifi", to: "2600:1::a00:1"),
                cellular: FixedCellularSource(snapshot: v6OnlyCellular), nat64: FixedNAT64Source(answers: []))
            defer { Task { await h.stop() } }
            #expect(Array(try await socksReply(h, "example.com").prefix(2)) == [5, 0])
        }

        @Test func onceAPrefixIsKnownANativeAddressWithAPrivateLookingTailIsAllowed() async throws {
            let prefix = NAT64Prefix(GreedProtocol.IPv6Address(string: "2a00:1450:4000::")!, length: 96)!
            let answers = NAT64Discovery.wellKnownIPv4.map { prefix.synthesize($0) }
            let h = try await makeHarness(
                security: guarded(), dialer: connectedVia("pdp_ip0", "cellular", to: "2606:4700::a00:1"),
                cellular: FixedCellularSource(snapshot: v6OnlyCellular), nat64: FixedNAT64Source(answers: answers))
            defer { Task { await h.stop() } }
            let reply = try await socksReply(h, "example.com")
            #expect(Array(reply.prefix(2)) == [5, 0], "a working network must not get a spurious refusal")
            #expect(await h.snapshot().refusedByReason["targetGuard"] == nil)
        }

        @Test func aSynthesisOfAPrivateAddressThroughTheKnownPrefixIsStillRefused() async throws {
            let prefix = NAT64Prefix(GreedProtocol.IPv6Address(string: "2a00:1450:4000::")!, length: 96)!
            let answers = NAT64Discovery.wellKnownIPv4.map { prefix.synthesize($0) }
            let synthesized = prefix.synthesize(GreedProtocol.IPv4Address(10, 0, 0, 1))
            let remote = "\(synthesized)"
            let h = try await makeHarness(
                security: guarded(), dialer: connectedVia("pdp_ip0", "cellular", to: remote),
                cellular: FixedCellularSource(snapshot: v6OnlyCellular), nat64: FixedNAT64Source(answers: answers))
            defer { Task { await h.stop() } }
            #expect(Array(try await socksReply(h, "example.com").prefix(2)) == [5, 2])
        }

        // MARK: a literal's synthesis wait has its own bound

        @Test func aSynthesisThatNeverAnswersFallsBackToTheLiteralAtItsOwnTimeout() async throws {
            struct Silent: AddressSynthesizer {
                func synthesize(_ address: GreedProtocol.IPv4Address, queue: DispatchSerialQueue, completion: @escaping @Sendable ([GreedProtocol.IPv6Address]) -> Void) {}
            }
            var limits = ProxyLimits.fast
            limits.connectTimeout = 5
            limits.synthesisTimeout = 0.3
            let lab = LabConfig(egressPolicy: .wifiProhibited, ipv4LiteralStrategy: .gaiSynthesis, verifyCellularOnReady: false, keepalive: .allOff)
            let dual = CellularPathSnapshot(status: CellularStatus(status: .satisfied, interfaceName: "pdp_ip0", supportsIPv4: false, supportsIPv6: true), interfaceIndex: 7)
            let h = try await makeHarness(
                lab: lab, security: guarded(), limits: limits, dialer: connectedVia("pdp_ip0", "cellular", to: "2606:4700::1"),
                cellular: FixedCellularSource(snapshot: dual), synthesizer: Silent())
            defer { Task { await h.stop() } }
            _ = await h.eventually { $0.cellular.status == .satisfied }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            try await c.send([5, 1, 0])
            _ = await c.receive(exactly: 2)
            try await c.send(socks5Request(.ipv4([8, 8, 8, 8]), port: 443))
            let started = ContinuousClock.now
            let (reply, _) = await c.receive(exactly: 10, timeout: 3)
            #expect(Array(reply.prefix(2)) == [5, 0], "the literal is dialled once the synthesis wait is over")
            #expect(started.duration(to: .now) < .seconds(2))
        }
    }
}
