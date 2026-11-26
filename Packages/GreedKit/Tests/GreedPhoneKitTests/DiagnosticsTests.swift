import Foundation
import GreedPhoneKit
import GreedProtocol
import GreedProxy
import GreedSupport
import GreedTestSupport
import Testing

extension SocketTests {
@Suite("Diagnostics collector")
struct DiagnosticsTests {
    func collector(port: UInt16) -> DiagnosticsCollector {
        DiagnosticsCollector(
            endpoints: DiagnosticsEndpoints(
                publicIP: ProbeEndpoint(host: "127.0.0.1", port: port, path: "/ip", tls: false),
                speed: ProbeEndpoint(host: "127.0.0.1", port: port, path: "/bytes/200000?seed=3", tls: false)
            ),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
    }

    @Test func probeReportsInterfaceAndLocalAddress() async throws {
        let origin = try await LocalOrigin.start(.http)
        defer { origin.stop() }
        let probe = await collector(port: origin.port).probe(name: "defaultRoute", policy: .systemDefault, timeout: 5)
        #expect(probe.result?.ok == true)
        #expect(probe.result?.address == "198.51.100.7")
        #expect(probe.result?.interfaceName == "lo0")
        #expect(probe.localAddress == "127.0.0.1")
        #expect(!probe.expectsCellular && !probe.violatesPin)
    }

    @Test func aPinnedPolicyThatLandsOnLoopbackIsFlagged() async throws {
        // On a Mac the cellular requirement cannot be met, so the probe fails and cannot be called a violation;
        // what matters is that a successful non-cellular result under a cellular policy would be.
        let origin = try await LocalOrigin.start(.http)
        defer { origin.stop() }
        let probe = await collector(port: origin.port).probe(name: "cellularRequired", policy: .cellularRequired, timeout: 3)
        #expect(probe.expectsCellular)
        #expect(probe.violatesPin == (probe.result?.ok == true && probe.result?.interfaceType != "cellular"))
    }

    @Test func simulatorSelftestSkipsPinnedProbesAndSaysSo() async throws {
        let origin = try await LocalOrigin.start(.http)
        defer { origin.stop() }
        let context = SelftestContext(egressPolicy: .systemDefault, cellular: .unknown, isSimulator: true)
        let report = await collector(port: origin.port).runSelftest(context: context, options: SelftestOptions(includeSpeed: true, probeTimeout: 5))
        #expect(report.apiVersion == Wire.apiVersion)
        #expect(report.generatedAt == "2027-01-15T08:00:00Z")
        #expect(report.contexts.map(\.name) == ["defaultRoute", "cellularRequired", "cellularInterface"])
        #expect(report.contexts[0].result?.address == "198.51.100.7")
        #expect(report.contexts[1].skippedReason != nil && report.contexts[1].result == nil)
        #expect(report.defaultAndPinnedDiffer == nil)
        #expect(report.nat64?.ok == false)
        #expect(report.speed?.ok == true && report.speed?.bytes == 200_000)
        #expect(report.interfaces.contains { $0.name == "lo0" && $0.functionalType == "loopback" })
        #expect(report.containsPublicIP)
        #expect(!report.notes.isEmpty)
    }

    @Test func speedLegHonoursTheRequestedBytes() async throws {
        let origin = try await LocalOrigin.start(.http)
        defer { origin.stop() }
        let context = SelftestContext(egressPolicy: .systemDefault, cellular: .unknown, isSimulator: true)
        let options = SelftestOptions(includeSpeed: true, probeTimeout: 5, speedBytes: 100_000, speedSeconds: 10)
        let report = await collector(port: origin.port).runSelftest(context: context, options: options)
        let speed = try #require(report.speed)
        #expect(speed.ok && speed.bytes >= 100_000 && speed.bytes < 200_000, "stopped near the cap, not at the 200000 the origin offers")
        #expect(report.notes.contains { $0.hasPrefix("Speed test moved") })
    }

    @Test func theRequestMapsToOptions() {
        let o = SelftestOptions(SelftestRequest(speed: true, speedBytes: 5_000_000, speedSeconds: 8))
        #expect(o.includeSpeed && o.speedBytes == 5_000_000 && o.speedSeconds == 8)
        #expect(!SelftestOptions(SelftestRequest()).includeSpeed)
        #expect(SelftestOptions().speedBytes == 25_000_000, "the phone screen keeps its larger test")
    }

    @Test func speedTestIsOptIn() async throws {
        let origin = try await LocalOrigin.start(.http)
        defer { origin.stop() }
        let context = SelftestContext(egressPolicy: .systemDefault, cellular: .unknown, isSimulator: true)
        let report = await collector(port: origin.port).runSelftest(context: context)
        #expect(report.speed == nil)
    }

    @Test func localAddressPrefersIPv4() {
        let v4 = IPAddress(string: "10.1.2.3")!
        let v6 = IPAddress(string: "fe80::1")!
        let iface = NetworkInterface(
            name: "x0", index: 9, flags: [.up], functionalType: .wifi,
            addresses: [InterfaceAddress(address: v6), InterfaceAddress(address: v4)]
        )
        #expect(DiagnosticsCollector.localAddress(ofInterfaceNamed: "x0", in: [iface]) == "10.1.2.3")
        #expect(DiagnosticsCollector.localAddress(ofInterfaceNamed: "nope", in: [iface]) == nil)
    }

    @Test func surveyIncludesLoopback() {
        let survey = DiagnosticsCollector().survey()
        #expect(survey.interfaces.contains { $0.name == "lo0" })
        #expect(!survey.hotspotActive || survey.interfaces.contains { $0.name.hasPrefix("bridge") })
    }
}
}
