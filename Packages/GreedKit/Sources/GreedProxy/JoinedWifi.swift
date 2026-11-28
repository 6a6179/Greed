import GreedProtocol
import GreedSupport

/// Decides from positive evidence only whether a peer reached the phone over the Wi-Fi network the phone has joined.
/// On an iPhone that interface is `en0`; the hotspot is a bridge. No evidence means no, so a wrong guess can only
/// let a peer in, never cut off the hotspot link. No address range is assumed for the hotspot.
public enum JoinedWifi {
    public static let interfaceName = Wire.joinedWifiInterface

    /// The evidence, strongest first, and the first step that can answer does:
    /// 1. A peer that is not on the LAN is not this rule's business.
    /// 2. A link-local IPv6 peer whose scope interface is known: that is the kernel's own statement, so it is yes for
    ///    `en0` and no for anything else, whatever the rest says.
    /// 3. A peer inside the subnet of one of `en0`'s own addresses: yes.
    /// 4. A peer inside the subnet of an address of another interface that is up (the hotspot bridge, say): no. It is
    ///    on-link there, so the path guess below may not refuse it.
    /// 5. The path guess: yes only when the path names exactly `en0`.
    ///
    /// - Parameters:
    ///   - scopeInterface: the interface a link-local IPv6 peer is scoped to, from its endpoint; nil when unknown.
    ///   - pathInterfaces: names the accepted connection's path lists, nil when it has none.
    ///   - interfaces: the interface inventory, read only for a LAN peer that step 2 did not settle.
    public static func evidence(
        peer: GreedProtocol.IPAddress, scopeInterface: String? = nil, pathInterfaces: [String]?,
        interfaces: @autoclosure () -> [NetworkInterface], interfaceName: String = interfaceName
    ) -> Bool {
        guard PeerAdmission.classify(peer) == .lan else { return false }
        if let scope = scopeInterface, case .v6(let v6) = peer, AddressClass.classify(v6) == .linkLocal {
            return scope == interfaceName
        }
        let inventory = interfaces().filter(\.isUp)
        if insideSubnet(peer: peer, of: inventory.filter { $0.name == interfaceName }) { return true }
        if insideSubnet(peer: peer, of: inventory.filter { $0.name != interfaceName && $0.functionalType != .loopback && !$0.flags.contains(.loopback) }) {
            return false
        }
        return pathInterfaces == [interfaceName]
    }

    /// Whether `peer` lies in the subnet of one of the given interfaces' own addresses. Link-local peers never match:
    /// every interface has a link-local prefix and the prefix cannot say which one the peer came in on.
    static func insideSubnet(peer rawPeer: GreedProtocol.IPAddress, of interfaces: [NetworkInterface]) -> Bool {
        guard PeerAdmission.classify(rawPeer) == .lan else { return false }
        // A v4 client on a dual-stack socket can show up as a mapped v6 address.
        let peer = PeerAdmission.unmapped(rawPeer)
        let cls = AddressClass.classify(peer)
        guard cls != .linkLocal else { return false }
        for iface in interfaces where iface.isUp {
            for a in iface.addresses {
                guard let prefix = a.prefixLength, prefix > 0 else { continue }
                switch (peer, a.address) {
                case (.v4(let p), .v4(let own)):
                    if p.isInside(own, prefix: prefix) { return true }
                case (.v6(let p), .v6(let own)):
                    guard AddressClass.classify(own) == .uniqueLocal else { continue }
                    if sameBits(p.bytes, own.bytes, prefix) { return true }
                default: continue
                }
            }
        }
        return false
    }

    private static func sameBits(_ a: [UInt8], _ b: [UInt8], _ prefix: Int) -> Bool {
        guard a.count == b.count, prefix <= a.count * 8 else { return false }
        let full = prefix / 8
        if a[..<full] != b[..<full] { return false }
        let rest = prefix % 8
        if rest == 0 { return true }
        let mask = UInt8(truncatingIfNeeded: 0xff << (8 - rest))
        return (a[full] & mask) == (b[full] & mask)
    }
}
