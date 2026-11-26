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
            let dialer = ScriptedDialer { _ in .connected(NWConnection(host: "127.0.0.1", port: 9, using: .tcp), DialInfo(remoteAddress: remote)) }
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
    }
}
