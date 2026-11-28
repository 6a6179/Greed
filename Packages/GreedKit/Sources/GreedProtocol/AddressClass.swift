public enum AddressClass: String, Sendable, Hashable, CaseIterable {
    /// 0.0.0.0/8 and `::`
    case thisNetwork
    case loopback
    /// RFC 1918
    case privateUse
    case linkLocal
    /// 100.64.0.0/10
    case sharedAddressSpace
    /// 198.18.0.0/15, which is also the Mac's fake-IP range
    case benchmarking
    /// 192.0.0.0/24
    case protocolAssignment
    case documentation
    case multicast
    /// 240.0.0.0/4 (minus broadcast) and IPv6 space outside 2000::/3 that is not otherwise named
    case reserved
    case broadcast
    /// fc00::/7
    case uniqueLocal
    case global

    /// Classes the target guard refuses. Documentation space is unroutable but harmless, so it is allowed.
    public var isRefusedAsTarget: Bool {
        switch self {
        case .global, .documentation: false
        default: true
        }
    }
}

extension AddressClass {
    /// Classifies an address. IPv4-mapped and NAT64-embedded IPv6 addresses take the class of the IPv4 address inside them,
    /// so `::ffff:10.0.0.1` is `privateUse`. Pass learned NAT64 prefixes to see through carrier-specific ones;
    /// `64:ff9b::/96` is always recognised.
    public static func classify(_ address: IPAddress, nat64Prefixes: [NAT64Prefix] = []) -> AddressClass {
        switch address {
        case .v4(let v4): return classify(v4)
        case .v6(let v6): return classify(v6, nat64Prefixes: nat64Prefixes)
        }
    }

    public static func classify(_ a: IPv4Address) -> AddressClass {
        func inside(_ n: IPv4Address, _ p: Int) -> Bool { a.isInside(n, prefix: p) }
        if inside(IPv4Address(0, 0, 0, 0), 8) { return .thisNetwork }
        if inside(IPv4Address(127, 0, 0, 0), 8) { return .loopback }
        if inside(IPv4Address(10, 0, 0, 0), 8) || inside(IPv4Address(172, 16, 0, 0), 12) || inside(IPv4Address(192, 168, 0, 0), 16) {
            return .privateUse
        }
        if inside(IPv4Address(169, 254, 0, 0), 16) { return .linkLocal }
        if inside(IPv4Address(100, 64, 0, 0), 10) { return .sharedAddressSpace }
        if inside(IPv4Address(198, 18, 0, 0), 15) { return .benchmarking }
        if inside(IPv4Address(192, 0, 0, 0), 24) { return .protocolAssignment }
        if inside(IPv4Address(192, 0, 2, 0), 24) || inside(IPv4Address(198, 51, 100, 0), 24) || inside(IPv4Address(203, 0, 113, 0), 24) {
            return .documentation
        }
        if inside(IPv4Address(224, 0, 0, 0), 4) { return .multicast }
        if a.value == UInt32.max { return .broadcast }
        if inside(IPv4Address(240, 0, 0, 0), 4) { return .reserved }
        return .global
    }

    public static func classify(_ a: IPv6Address, nat64Prefixes: [NAT64Prefix] = []) -> AddressClass {
        if let embedded = embeddedIPv4(in: a, nat64Prefixes: nat64Prefixes) { return classify(embedded) }
        let b = a.bytes
        if b == IPv6Address.unspecified.bytes { return .thisNetwork }
        if b == IPv6Address.loopback.bytes { return .loopback }
        if b[0] == 0xfe && (b[1] & 0xc0) == 0x80 { return .linkLocal }
        if (b[0] & 0xfe) == 0xfc { return .uniqueLocal }
        if b[0] == 0xff { return .multicast }
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0d && b[3] == 0xb8 { return .documentation }
        // 6to4 carries an IPv4 address in bits 16-47; classify what it points at.
        if b[0] == 0x20 && b[1] == 0x02, let v4 = IPv4Address(bytes: b[2..<6]) {
            return classify(v4)
        }
        if (b[0] & 0xe0) == 0x20 { return .global }
        return .reserved
    }

    /// The IPv4 address inside an IPv4-mapped (`::ffff:0:0/96`), well-known NAT64 (`64:ff9b::/96`) or given-prefix address.
    public static func embeddedIPv4(in a: IPv6Address, nat64Prefixes: [NAT64Prefix] = []) -> IPv4Address? {
        let b = a.bytes
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff {
            return IPv4Address(bytes: b[12..<16])
        }
        if let v4 = NAT64Prefix.wellKnown.extract(from: a) { return v4 }
        for prefix in nat64Prefixes {
            if let v4 = prefix.extract(from: a) { return v4 }
        }
        return nil
    }
}

/// Decides whether a connect target is allowed. Run it on the literal before dialling and again on the resolved
/// remote endpoint when the connection becomes ready, before any success reply or payload byte.
public struct TargetGuard: Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        case addressClass(AddressClass)
        case localName
        /// The connection reported no remote endpoint to check, so it was refused unchecked.
        case noRemoteAddress

        /// A closed set of words for counting refusals: an address class name, never a host or an address.
        public var key: String {
            switch self {
            case .addressClass(let cls): cls.rawValue
            case .localName: "localName"
            case .noRemoteAddress: "noRemoteAddress"
            }
        }
    }

    public enum Verdict: Sendable, Equatable {
        case allow
        case deny(Reason)

        public var isAllowed: Bool { self == .allow }
    }

    public var enabled: Bool
    /// Learned carrier prefixes, so a synthesised address that embeds a private IPv4 address is still seen as private.
    public var nat64Prefixes: [NAT64Prefix]
    /// The path is IPv6-only and no NAT64 prefix is known, so a global-looking IPv6 address may still be a carrier
    /// synthesis of a private IPv4 one. Fail closed: refuse one whose low 32 bits are an address no one may be sent to.
    /// 0.0.0.0/8 is not on the list, because small interface identifiers (`...::200e`) are everywhere in native space.
    /// A random native address trips the rule about one time in a hundred; that is the price of failing closed.
    public var suspectUnknownNAT64: Bool

    public init(enabled: Bool = true, nat64Prefixes: [NAT64Prefix] = [], suspectUnknownNAT64: Bool = false) {
        self.enabled = enabled
        self.nat64Prefixes = nat64Prefixes
        self.suspectUnknownNAT64 = suspectUnknownNAT64
    }

    public func evaluate(_ target: Target) -> Verdict {
        switch target.host {
        case .ip(let ip): return evaluate(address: ip)
        case .domain(let name): return evaluate(name: name)
        }
    }

    public func evaluate(address: IPAddress) -> Verdict {
        guard enabled else { return .allow }
        let cls = AddressClass.classify(address, nat64Prefixes: nat64Prefixes)
        if cls.isRefusedAsTarget { return .deny(.addressClass(cls)) }
        if suspectUnknownNAT64, case .v6(let v6) = address, cls == .global, let tail = IPv4Address(bytes: v6.bytes[12..<16]) {
            switch AddressClass.classify(tail) {
            case let inner where [.loopback, .privateUse, .linkLocal, .sharedAddressSpace, .benchmarking].contains(inner):
                return .deny(.addressClass(inner))
            default: break
            }
        }
        return .allow
    }

    public func evaluate(name: String) -> Verdict {
        guard enabled else { return .allow }
        var lowered = name.lowercased()
        if lowered.hasSuffix(".") { lowered.removeLast() }
        if lowered == "localhost" || lowered.hasSuffix(".localhost") || lowered.hasSuffix(".local") {
            return .deny(.localName)
        }
        return .allow
    }
}

public enum PeerClass: Sendable, Hashable {
    case loopback
    /// Private, link-local, ULA or 192.0.0.0/29: the shapes a hotspot bridge or USB-Ethernet link produces.
    case lan
    /// Anything else, including globally routable and unspecified sources.
    case other
}

public enum AdmissionRefusal: Sendable, Equatable {
    /// Globally routable or otherwise non-local source address.
    case nonLocalPeer
    case lanAccessOff
    /// Arrived over the Wi-Fi network the phone has joined, not over its own hotspot.
    case joinedWifi
    /// Loopback source address that did not arrive on a loopback interface.
    case spoofedLoopback
}

public enum AdmissionDecision: Sendable, Equatable {
    case admit
    case refuse(AdmissionRefusal)
}

public enum PeerAdmission {
    public static func classify(_ peer: IPAddress) -> PeerClass {
        switch unmapped(peer) {
        case .v4(let v4):
            switch AddressClass.classify(v4) {
            case .loopback: return .loopback
            case .privateUse, .linkLocal: return .lan
            case .protocolAssignment: return v4.isInside(IPv4Address(192, 0, 0, 0), prefix: 29) ? .lan : .other
            default: return .other
            }
        case .v6(let v6):
            // A peer is never trusted because of an address it merely embeds, so NAT64 forms are not looked through.
            if NAT64Prefix.wellKnown.matches(v6) { return .other }
            switch AddressClass.classify(v6) {
            case .loopback: return .loopback
            case .linkLocal, .uniqueLocal: return .lan
            default: return .other
            }
        }
    }

    /// Admission by source address class, on top of whatever the listener's bind strategy already excludes.
    /// `arrivedOnLoopbackInterface` is nil when the platform cannot tell; a loopback address is then trusted on its own.
    /// `arrivedOnJoinedWifi` is true only on positive evidence that the peer came in over the Wi-Fi the phone has joined;
    /// nil and false both admit, so a wrong guess can never cut off the hotspot.
    public static func decide(
        peer: IPAddress, lanAccess: LanAccess, arrivedOnLoopbackInterface: Bool? = nil, arrivedOnJoinedWifi: Bool? = nil
    ) -> AdmissionDecision {
        switch classify(peer) {
        case .loopback:
            if arrivedOnLoopbackInterface == false { return .refuse(.spoofedLoopback) }
            return .admit
        case .lan:
            guard lanAccess == .on else { return .refuse(.lanAccessOff) }
            if arrivedOnJoinedWifi == true { return .refuse(.joinedWifi) }
            return .admit
        case .other:
            return .refuse(.nonLocalPeer)
        }
    }

    /// The IPv4 address inside a v4-mapped v6 one, else the address itself.
    public static func unmapped(_ peer: IPAddress) -> IPAddress {
        if case .v6(let v6) = peer, let mapped = mappedIPv4(v6) { return .v4(mapped) }
        return peer
    }

    private static func mappedIPv4(_ a: IPv6Address) -> IPv4Address? {
        let b = a.bytes
        guard b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff else { return nil }
        return IPv4Address(bytes: b[12..<16])
    }
}
