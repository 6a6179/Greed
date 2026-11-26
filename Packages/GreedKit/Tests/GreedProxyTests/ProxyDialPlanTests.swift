import Foundation
import GreedProtocol
import GreedProxy
import GreedSupport
import GreedTestSupport
import Network
import Synchronization
import Testing

extension ProxyTests {
    @Suite struct DialPlanning {
        private static let cellularV6Only = CellularPathSnapshot(
            status: CellularStatus(status: .satisfied, interfaceName: "pdp_ip0", supportsIPv4: false, supportsIPv6: true),
            interfaceIndex: 7
        )
        private static let cellularDual = CellularPathSnapshot(
            status: CellularStatus(status: .satisfied, interfaceName: "pdp_ip0", supportsIPv4: true, supportsIPv6: true),
            interfaceIndex: 7
        )
        private static let carrierPrefix = GreedProtocol.IPv6Address(string: "2a00:1450:4000::")!

        private func answers(for v4: [UInt8]) -> [GreedProtocol.IPv6Address] {
            let p = NAT64Prefix(Self.carrierPrefix, length: 96)!
            return NAT64Discovery.wellKnownIPv4.map { p.synthesize($0) }
        }

        /// Runs one SOCKS5 CONNECT against an engine with a recording dialer that fails, and returns the dial request.
        private func plan(
            target: SocksTarget, lab: LabConfig, cellular: CellularPathSnapshot, prefixAnswers: [GreedProtocol.IPv6Address] = [],
            synthesizer: any AddressSynthesizer = FailingSynthesizer(), guardOn: Bool = true
        ) async throws -> (DialRequest?, EngineSnapshot) {
            let recorder = RecordingDialer(ScriptedDialer { _ in .failed(.general, detail: nil) })
            var sec = SecurityConfig.simulatorDefault
            sec.targetGuardEnabled = guardOn
            let h = try await makeHarness(
                lab: lab, security: sec, dialer: recorder, cellular: FixedCellularSource(snapshot: cellular),
                nat64: FixedNAT64Source(answers: prefixAnswers), synthesizer: synthesizer
            )
            defer { Task { await h.stop() } }
            _ = await h.eventually { $0.cellular.status == cellular.status.status }
            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            try await c.send([5, 1, 0])
            _ = await c.receive(exactly: 2)
            try await c.send(socks5Request(target, port: 443))
            _ = await c.receive(exactly: 10, timeout: 5)
            return (recorder.requests.withLock { $0.first }, await h.snapshot())
        }

        private func lab(_ strategy: IPv4LiteralStrategy, egress: EgressPolicy = .wifiProhibited) -> LabConfig {
            LabConfig(egressPolicy: egress, ipv4LiteralStrategy: strategy, verifyCellularOnReady: false, keepalive: .allOff)
        }

        @Test func autoDialsTheLiteralWhenCellularHasIPv4() async throws {
            let (req, _) = try await plan(target: .ipv4([8, 8, 8, 8]), lab: lab(.auto), cellular: Self.cellularDual, prefixAnswers: answers(for: [8, 8, 8, 8]))
            #expect(req?.attempts.map(\.label) == ["direct"])
        }

        @Test func autoSynthesisesThroughTheDiscoveredPrefixWhenIPv4IsAbsent() async throws {
            let (req, snap) = try await plan(target: .ipv4([8, 8, 8, 8]), lab: lab(.auto), cellular: Self.cellularV6Only, prefixAnswers: answers(for: [8, 8, 8, 8]))
            let attempts = try #require(req?.attempts)
            #expect(attempts.map(\.label) == ["nat64", "direct"])
            let expected = NAT64Prefix(Self.carrierPrefix, length: 96)!.synthesize(GreedProtocol.IPv4Address(8, 8, 8, 8))
            #expect(attempts[0].host == NWEndpoint.Host.ipv6(Network.IPv6Address(Data(expected.bytes))!))
            #expect(snap.learnedNAT64Prefixes == ["\(Self.carrierPrefix)/96"])
            #expect(req?.egress == .wifiProhibited)
        }

        @Test func noPrefixFallsBackToTheLiteral() async throws {
            let (req, snap) = try await plan(target: .ipv4([8, 8, 8, 8]), lab: lab(.pref64), cellular: Self.cellularV6Only, prefixAnswers: [])
            #expect(req?.attempts.map(\.label) == ["direct"])
            #expect(snap.learnedNAT64Prefixes.isEmpty)
        }

        @Test func directStrategyNeverSynthesises() async throws {
            let (req, _) = try await plan(target: .ipv4([8, 8, 8, 8]), lab: lab(.direct), cellular: Self.cellularV6Only, prefixAnswers: answers(for: [8, 8, 8, 8]))
            #expect(req?.attempts.map(\.label) == ["direct"])
        }

        @Test func privateLiteralsAreNeverSynthesisedEvenWithTheGuardOff() async throws {
            let (req, snap) = try await plan(target: .ipv4([10, 0, 0, 1]), lab: lab(.pref64), cellular: Self.cellularV6Only, prefixAnswers: answers(for: [10, 0, 0, 1]), guardOn: false)
            #expect(req?.attempts.map(\.label) == ["direct"])
            // The path's prefix is learned eagerly now, but nothing is ever synthesised from an internal literal.
            #expect(snap.learnedNAT64Prefixes.count <= 1)
        }

        @Test func gaiSynthesisUsesTheSystemAnswerFirst() async throws {
            let synthesized = GreedProtocol.IPv6Address(string: "64:ff9b::808:808")!
            let (req, _) = try await plan(target: .ipv4([8, 8, 8, 8]), lab: lab(.gaiSynthesis), cellular: Self.cellularV6Only, synthesizer: FixedSynthesizer(result: [synthesized]))
            #expect(req?.attempts.map(\.label) == ["nat64", "direct"])
        }

        @Test func domainsAndIPv6LiteralsAreNeverTouched() async throws {
            let (domain, _) = try await plan(target: .domain("example.com"), lab: lab(.auto), cellular: Self.cellularV6Only, prefixAnswers: answers(for: [1, 1, 1, 1]))
            #expect(domain?.attempts.map(\.label) == ["name"])
            let v6 = [0x26, 0x06, 0x47, 0x00] + [UInt8](repeating: 0, count: 11) + [0x11]
            let (literal, _) = try await plan(target: .ipv6(v6), lab: lab(.auto), cellular: Self.cellularV6Only)
            #expect(literal?.attempts.map(\.label) == ["direct"])
        }

        @Test func systemDefaultEgressIgnoresCellularStateForAuto() async throws {
            let (req, _) = try await plan(target: .ipv4([8, 8, 8, 8]), lab: lab(.auto, egress: .systemDefault), cellular: Self.cellularV6Only, prefixAnswers: answers(for: [8, 8, 8, 8]))
            #expect(req?.attempts.map(\.label) == ["direct"])
        }

        @Test func requestCarriesTheEgressPolicyAndVerification() async throws {
            let l = LabConfig(egressPolicy: .cellularRequired, ipv4LiteralStrategy: .direct, verifyCellularOnReady: true, keepalive: .allOff)
            let (req, _) = try await plan(target: .domain("example.com"), lab: l, cellular: Self.cellularDual)
            #expect(req?.egress == .cellularRequired)
            #expect(req?.verifyCellularOnReady == true)
        }

        @Test func nat64ResolverCachesPerPathAndInvalidates() async throws {
            let counter = CountingSource(answers: answers(for: [1, 1, 1, 1]))
            let queue = DispatchSerialQueue(label: "t")
            let resolver = NAT64Resolver(source: counter, queue: queue)
            let first = await withCheckedContinuation { c in resolver.prefix(key: "pdp_ip0", interfaceIndex: 7) { c.resume(returning: $0) } }
            let second = await withCheckedContinuation { c in resolver.prefix(key: "pdp_ip0", interfaceIndex: 7) { c.resume(returning: $0) } }
            #expect(first == second && first != nil)
            #expect(counter.calls == 1)
            resolver.invalidate()
            _ = await withCheckedContinuation { c in resolver.prefix(key: "pdp_ip0", interfaceIndex: 7) { c.resume(returning: $0) } }
            #expect(counter.calls == 2)
            #expect(resolver.learnedPrefixes.count == 1)
        }

        @Test func nat64ResolverRemembersFailuresBrieflyAndDoesNotRequeryPerConnection() async throws {
            let counter = CountingSource(answers: [])
            let resolver = NAT64Resolver(source: counter, queue: DispatchSerialQueue(label: "t2"))
            for _ in 0..<5 {
                let p = await withCheckedContinuation { c in resolver.prefix(key: "pdp_ip0", interfaceIndex: 7) { c.resume(returning: $0) } }
                #expect(p == nil)
            }
            #expect(counter.calls == 1)
        }
    }
}

struct FixedSynthesizer: AddressSynthesizer {
    var result: [GreedProtocol.IPv6Address]
    func synthesize(_ address: GreedProtocol.IPv4Address, queue: DispatchSerialQueue, completion: @escaping @Sendable ([GreedProtocol.IPv6Address]) -> Void) {
        let r = result
        queue.async { completion(r) }
    }
}

final class CountingSource: NAT64PrefixSource {
    let answers: [GreedProtocol.IPv6Address]
    private let n = Mutex(0)
    init(answers: [GreedProtocol.IPv6Address]) { self.answers = answers }
    var calls: Int { n.withLock { $0 } }
    func lookup(interfaceIndex: UInt32, queue: DispatchSerialQueue, completion: @escaping @Sendable ([GreedProtocol.IPv6Address]) -> Void) {
        n.withLock { $0 += 1 }
        let a = answers
        queue.async { completion(a) }
    }
}
