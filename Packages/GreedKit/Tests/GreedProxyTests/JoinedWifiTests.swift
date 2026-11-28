import GreedProtocol
import GreedProxy
import GreedSupport
import Synchronization
import Testing

/// Positive evidence only: no evidence, or evidence about another interface, must never refuse.
@Suite("Joined Wi-Fi evidence")
struct JoinedWifiTests {
    private static func iface(_ name: String, up: Bool = true, type: InterfaceFunctionalType = .other, _ addresses: [(String, Int)]) -> NetworkInterface {
        NetworkInterface(
            name: name, index: 1, flags: up ? [.up, .running] : [], functionalType: type,
            addresses: addresses.map { InterfaceAddress(address: GreedProtocol.IPAddress(string: $0.0)!, prefixLength: $0.1) }
        )
    }

    private func joined(_ peer: String, scope: String? = nil, path: [String]? = nil, _ interfaces: [NetworkInterface]) -> Bool {
        JoinedWifi.evidence(peer: GreedProtocol.IPAddress(string: peer)!, scopeInterface: scope, pathInterfaces: path, interfaces: interfaces)
    }

    private let hotspot = [Self.iface("en0", [("192.168.1.20", 24)]), Self.iface("bridge100", [("172.20.10.1", 28)])]

    // Documentation-range stand-ins for a home network, plus the generic iPhone hotspot range.
    private let wifi = ["192.168.1.20", "fd00:1::20"]

    @Test func aPathThatNamesOnlyEn0IsPositiveEvidence() {
        #expect(joined("172.20.10.2", path: ["en0"], []))
    }

    @Test func aPathThatNamesAnotherInterfaceOrSeveralIsNoEvidence() {
        #expect(!joined("172.20.10.2", path: ["bridge100"], []))
        #expect(!joined("172.20.10.2", path: ["en0", "pdp_ip0"], []))
        #expect(!joined("172.20.10.2", path: [], []))
        #expect(!joined("172.20.10.2", path: nil, []))
    }

    @Test func aPeerInsideEn0sSubnetIsPositiveEvidence() {
        let inv = [Self.iface("en0", [("192.168.1.20", 24)]), Self.iface("bridge100", [("172.20.10.1", 28)])]
        #expect(joined("192.168.1.77", inv))
        #expect(!joined("192.168.2.77", inv), "another subnet is not the joined network")
        #expect(!joined("172.20.10.2", inv), "a hotspot client is on the bridge, not en0")
    }

    @Test func aUniqueLocalPeerInsideEn0sPrefixIsPositiveEvidence() {
        let inv = [Self.iface("en0", [("fd00:1::20", 64)])]
        #expect(joined("fd00:1::99", inv))
        #expect(!joined("fd00:2::99", inv))
    }

    @Test func linkLocalPeersNeverMatchBecauseEveryInterfaceHasThatPrefix() {
        let inv = [Self.iface("en0", [("fe80::1", 64), ("169.254.3.4", 16)])]
        #expect(!joined("fe80::2", inv))
        #expect(!joined("169.254.9.9", inv))
    }

    @Test func noEn0AnEn0ThatIsDownOrOneWithoutAPrefixIsNoEvidence() {
        #expect(!joined("192.168.1.77", []))
        #expect(!joined("192.168.1.77", [Self.iface("en0", up: false, [("192.168.1.20", 24)])]))
        #expect(!joined("192.168.1.77", [Self.iface("en0", [("192.168.1.20", 0)])]))
        #expect(!joined("192.168.1.77", [Self.iface("en1", [("192.168.1.20", 24)])]), "only en0 is the joined Wi-Fi")
    }

    @Test func globalAndLoopbackPeersAreNotThisRulesBusiness() {
        let inv = [Self.iface("en0", [("192.0.2.5", 24)])]
        #expect(!joined("192.0.2.9", inv))
        #expect(!joined("127.0.0.1", inv))
    }

    @Test func aMappedV6PeerIsMatchedAsItsV4Address() {
        let inv = [Self.iface("en0", [("192.168.1.20", 24)])]
        #expect(joined("::ffff:192.168.1.77", inv))
        #expect(!joined("::ffff:192.168.2.77", inv))
    }

    @Test func theInventoryIsNotReadForAPeerThatIsNotOnTheLan() {
        let read = Mutex(0)
        func inventory() -> [NetworkInterface] { read.withLock { $0 += 1 }; return [] }
        // Outside #expect: the macro evaluates call arguments up front, which would defeat the lazy argument.
        let loopback = JoinedWifi.evidence(peer: GreedProtocol.IPAddress(string: "127.0.0.1")!, pathInterfaces: ["en0"], interfaces: inventory())
        let global = JoinedWifi.evidence(peer: GreedProtocol.IPAddress(string: "192.0.2.9")!, pathInterfaces: ["en0"], interfaces: inventory())
        let globalV6 = JoinedWifi.evidence(peer: GreedProtocol.IPAddress(string: "2001:db8::9")!, scopeInterface: "en0", pathInterfaces: ["en0"], interfaces: inventory())
        #expect(!loopback && !global && !globalV6)
        #expect(read.withLock { $0 } == 0)
    }

    @Test func aKnownScopeOfALinkLocalPeerIsTheKernelsWordAndNothingOverrulesIt() {
        // Scoped to a bridge: in, even though the path says exactly en0 and no subnet says otherwise.
        #expect(!joined("fe80::1234", scope: "bridge100", path: ["en0"], hotspot))
        // Scoped to en0: out, even though the path lists several interfaces and the inventory knows nothing of it.
        #expect(joined("fe80::1234", scope: "en0", path: ["bridge100", "pdp_ip0"], hotspot))
        #expect(joined("fe80::1234", scope: "en0", path: nil, []))
        #expect(!joined("fe80::1234", scope: "bridge100", path: ["en0"], []))
    }

    @Test func aLinkLocalPeerWithNoScopeFallsThroughToThePathRule() {
        #expect(joined("fe80::1234", scope: nil, path: ["en0"], hotspot))
        #expect(!joined("fe80::1234", scope: nil, path: ["en0", "pdp_ip0"], hotspot))
        #expect(!joined("fe80::1234", scope: nil, path: nil, hotspot))
        #expect(joined("169.254.9.9", scope: "bridge100", path: ["en0"], hotspot), "a v4 link-local peer has no scope to read")
    }

    @Test func aPeerInsideAnotherInterfacesSubnetIsOnLinkThereWhateverThePathSays() {
        #expect(!joined("172.20.10.2", path: ["en0"], hotspot))
        #expect(!joined("fd00:5::2", path: ["en0"], [Self.iface("en0", [("fd00:1::20", 64)]), Self.iface("bridge100", [("fd00:5::1", 64)])]))
        // Another interface that is down, or loopback, does not make a peer on-link anywhere.
        #expect(joined("172.20.10.2", path: ["en0"], [Self.iface("en0", [("192.168.1.20", 24)]), Self.iface("bridge100", up: false, [("172.20.10.1", 28)])]))
        #expect(joined("172.20.10.2", path: ["en0"], [Self.iface("lo0", type: .loopback, [("172.20.10.1", 28)])]))
    }

    @Test func aPeerInEn0sSubnetIsInEvenIfAnotherInterfaceContainsItToo() {
        let inv = [Self.iface("en0", [("192.168.1.20", 24)]), Self.iface("utun4", [("192.168.1.1", 16)])]
        #expect(joined("192.168.1.77", path: ["bridge100"], inv))
        #expect(joined("192.168.1.77", path: nil, inv))
    }

    @Test func aRoutedPeerInNoInterfacesSubnetIsInOnlyWhenThePathSaysExactlyEn0() {
        #expect(joined("10.0.0.7", path: ["en0"], hotspot))
        #expect(!joined("10.0.0.7", path: ["en0", "pdp_ip0"], hotspot))
        #expect(!joined("10.0.0.7", path: ["bridge100"], hotspot))
        #expect(!joined("10.0.0.7", path: nil, hotspot))
    }
}
