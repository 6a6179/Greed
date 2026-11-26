import Foundation
import GreedProtocol
import Network
import Synchronization
import Testing

@testable import GreedLink

/// Regressions for the second review of the LAN leg.
extension LinkTests {
    @Suite struct LanReviewFixes {
        private func state(counters: FakeCounters) -> LanState {
            var options = LanOptions()
            options.monitorBypass = true
            options.counters = counters
            options.clock = { 0 }
            return LanState(options: options)
        }

        private func activate(_ lan: LanState, _ candidate: LinkCandidate) {
            let probe = LanProbeResult(candidate: candidate, outcome: .failed("test"), milliseconds: 0)
            lan.noteCycle(LanCycleResult(candidates: [candidate], chosen: probe, failures: []))
        }

        @Test func aLanLinkOverAPlainRouterIsNotWatchedForBypass() {
            let counters = FakeCounters()
            counters.set("en0", 0)
            let lan = state(counters: counters)
            // The phone is a plain host on the home router's subnet: the Mac's router is not a phone address.
            let router = LinkCandidate(host: "192.168.1.1", interface: "en0", origin: .defaultRouter)
            activate(lan, LinkCandidate(host: "192.168.1.20", interface: "en0", origin: .usbLearned))
            lan.sampleLeak(routers: [router], link: .lan, ownPayload: 0)
            counters.set("en0", 50 << 20)
            lan.sampleLeak(routers: [router], link: .lan, ownPayload: 0)
            #expect(lan.hotspotInterfaces.isEmpty)
            #expect(lan.bypassedBytes() == 0)
        }

        @Test func aLanLinkOverAHotspotIsStillWatched() {
            let counters = FakeCounters()
            counters.set("en5", 0)
            let lan = state(counters: counters)
            lan.noteFetched(PairRecord(instanceID: "p", token: "t", port: 41080, addresses: [PairAddress(interface: "bridge100", family: "ipv4", address: "172.20.10.1")]))
            let router = LinkCandidate(host: "172.20.10.1", interface: "en5", origin: .defaultRouter)
            activate(lan, router)
            lan.sampleLeak(routers: [router], link: .lan, ownPayload: 0)
            counters.set("en5", 50 << 20)
            lan.sampleLeak(routers: [router], link: .lan, ownPayload: 10 << 20)
            #expect(lan.hotspotInterfaces == ["en5"])
            #expect(lan.bypassedBytes() > 30 << 20)
        }

        private final class CountingResolver: InterfaceResolver {
            let calls = Mutex(0)
            let interface: NWInterface
            init(interface: NWInterface) { self.interface = interface }
            func resolve(name: String) async -> NWInterface? {
                calls.withLock { $0 += 1 }
                return interface
            }
        }

        private func someInterface() async -> NWInterface? {
            for name in ["en0", "en1", "en2", "en5", "bridge100"] {
                if let found = await SystemInterfaceResolver().resolve(name: name) { return found }
            }
            return nil
        }

        @Test func theCachingResolverAsksOncePerLifetimeAndForgetsOnInvalidate() async throws {
            guard let real = await someInterface() else {
                Issue.record("no NWInterface is available to build the fixture from")
                return
            }
            let base = CountingResolver(interface: real)
            let now = Mutex(0.0)
            let cache = CachingInterfaceResolver(base: base, lifetime: 30, clock: { now.withLock { $0 } })
            for _ in 0..<50 { #expect(await cache.resolve(name: "x0") != nil) }
            #expect(base.calls.withLock { $0 } == 1)
            now.withLock { $0 = 31 }
            _ = await cache.resolve(name: "x0")
            #expect(base.calls.withLock { $0 } == 2)
            cache.invalidate(name: "x0")
            _ = await cache.resolve(name: "x0")
            #expect(base.calls.withLock { $0 } == 3)
        }

        @Test func theCachingResolverDoesNotRememberAMiss() async {
            let counting = CountingMiss()
            let cache = CachingInterfaceResolver(base: counting)
            #expect(await cache.resolve(name: "en9") == nil)
            #expect(await cache.resolve(name: "en9") == nil)
            #expect(counting.calls.withLock { $0 } == 2, "a miss must reach the base every time")
        }

        private final class CountingMiss: InterfaceResolver {
            let calls = Mutex(0)
            func resolve(name: String) async -> NWInterface? {
                calls.withLock { $0 += 1 }
                return nil
            }
        }
    }
}
