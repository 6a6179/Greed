import Foundation
import GreedProtocol
import GreedProxy
import GreedTestSupport
import Testing

extension ProxyTests {
    @Suite struct Probes {
        @Test func publicIPProbeReadsTheAnswerOverTheChosenEgress() async throws {
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let r = await DiagnosticsProbes.publicIP(egress: .systemDefault, endpoint: ProbeEndpoint(host: "127.0.0.1", port: origin.port, path: "/ip", tls: false), timeout: 5)
            #expect(r.ok, "\(r.error ?? "")")
            #expect(r.address == "198.51.100.7")
            #expect(r.interfaceType == "loopback")
        }

        @Test func publicIPProbeReportsNonsenseAndUnreachableHonestly() async throws {
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let nonsense = await DiagnosticsProbes.publicIP(egress: .systemDefault, endpoint: ProbeEndpoint(host: "127.0.0.1", port: origin.port, path: "/hello", tls: false), timeout: 5)
            #expect(!nonsense.ok && nonsense.error == "unrecognised answer")
            origin.stop()
            try await Task.sleep(for: .milliseconds(100))
            let dead = await DiagnosticsProbes.publicIP(egress: .systemDefault, endpoint: ProbeEndpoint(host: "127.0.0.1", port: origin.port, path: "/ip", tls: false), timeout: 3)
            #expect(!dead.ok && dead.error != nil)
        }

        @Test func pinnedEgressWithoutCellularFailsInsteadOfFallingBack() async throws {
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            // Requiring a cellular interface on a Mac with none must fail, never quietly use the default route.
            let r = await DiagnosticsProbes.publicIP(egress: .cellularRequired, endpoint: ProbeEndpoint(host: "127.0.0.1", port: origin.port, path: "/ip", tls: false), timeout: 3)
            #expect(!r.ok)
            let missing = await DiagnosticsProbes.publicIP(egress: .cellularInterface, cellularInterface: nil, endpoint: ProbeEndpoint(host: "127.0.0.1", port: origin.port, path: "/ip", tls: false), timeout: 3)
            #expect(!missing.ok && missing.error == "no cellular interface")
        }

        @Test func downloadSpeedProbeCountsBytes() async throws {
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let size = 8_000_000
            let r = await DiagnosticsProbes.downloadSpeed(egress: .systemDefault, endpoint: ProbeEndpoint(host: "127.0.0.1", port: origin.port, path: "/bytes/\(size)?seed=2", tls: false), timeout: 20)
            #expect(r.ok, "\(r.error ?? "")")
            #expect(r.bytes == size)
            #expect(r.bytesPerSecond > 0)
        }

        @Test func nat64ProbeInfersThePrefixAndReportsAbsence() async throws {
            let prefix = NAT64Prefix(GreedProtocol.IPv6Address(string: "64:ff9b::")!, length: 96)!
            let answers = NAT64Discovery.wellKnownIPv4.map { prefix.synthesize($0) }
            let found = await DiagnosticsProbes.nat64(interfaceIndex: 7, source: FixedNAT64Source(answers: answers))
            #expect(found.ok && found.prefix == "64:ff9b::/96")
            #expect(found.sampleSynthesis == "64:ff9b::101:101")

            let none = await DiagnosticsProbes.nat64(interfaceIndex: 7, source: FixedNAT64Source(answers: []))
            #expect(!none.ok && none.error != nil)
            let noInterface = await DiagnosticsProbes.nat64(interfaceIndex: nil)
            #expect(!noInterface.ok && noInterface.error == "no cellular interface")
        }
    }
}

extension ProxyTests {
    @Suite struct SystemSources {
        @Test func realDNSServiceLookupCompletesWithoutCrashing() async throws {
            // Exercises the dnssd plumbing (callback, queue, deallocation). The answer depends on the host network, so only
            // completion is asserted; on a network without DNS64 the result is empty.
            let index = if_nametoindex("lo0")
            let result = await DiagnosticsProbes.nat64(interfaceIndex: index, source: DNSServiceNAT64Source(timeout: 2))
            #expect(result.interfaceIndex == index)
            #expect(result.ok || result.error != nil)
        }

        @Test func realCellularMonitorReportsAStatusAndNoInterfaceOnAMac() async throws {
            let source = NWCellularPathSource()
            let queue = DispatchSerialQueue(label: "t-cell")
            let snapshot: CellularPathSnapshot = await withCheckedContinuation { continuation in
                let once = ProbeOnce()
                source.start(queue: queue) { if once.take() { continuation.resume(returning: $0) } }
            }
            source.cancel()
            #expect(snapshot.status.status != .unknown)
            if snapshot.interface == nil {
                #expect(snapshot.status.status != .satisfied)
                #expect(snapshot.status.unsatisfiedReason != nil)
            }
        }
    }
}
