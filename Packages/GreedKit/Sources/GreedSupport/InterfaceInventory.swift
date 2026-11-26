import Darwin
import Foundation
import GreedCShims
import GreedProtocol

public enum InterfaceFunctionalType: String, Codable, Sendable, CaseIterable {
    case unknown, loopback, wired, wifi, cellular, awdl, other

    init(shim: greed_if_functional_type_t) {
        switch shim {
        case GREED_IF_LOOPBACK: self = .loopback
        case GREED_IF_WIRED: self = .wired
        case GREED_IF_WIFI: self = .wifi
        case GREED_IF_CELLULAR: self = .cellular
        case GREED_IF_AWDL: self = .awdl
        case GREED_IF_OTHER: self = .other
        default: self = .unknown
        }
    }

    /// Asks the kernel. Works on iOS and macOS; returns `.unknown` for names it does not know.
    public static func query(interfaceNamed name: String) -> InterfaceFunctionalType {
        InterfaceFunctionalType(shim: greed_if_functional_type(name))
    }
}

public struct InterfaceFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let up = InterfaceFlags(rawValue: UInt32(IFF_UP))
    public static let running = InterfaceFlags(rawValue: UInt32(IFF_RUNNING))
    public static let loopback = InterfaceFlags(rawValue: UInt32(IFF_LOOPBACK))
    public static let pointToPoint = InterfaceFlags(rawValue: UInt32(IFF_POINTOPOINT))
    public static let broadcast = InterfaceFlags(rawValue: UInt32(IFF_BROADCAST))
    public static let multicast = InterfaceFlags(rawValue: UInt32(IFF_MULTICAST))

    public var names: [String] {
        var out: [String] = []
        if contains(.up) { out.append("up") }
        if contains(.running) { out.append("running") }
        if contains(.loopback) { out.append("loopback") }
        if contains(.pointToPoint) { out.append("pointToPoint") }
        if contains(.broadcast) { out.append("broadcast") }
        if contains(.multicast) { out.append("multicast") }
        return out
    }
}

public struct InterfaceAddress: Sendable, Hashable {
    public var address: IPAddress
    public var prefixLength: Int?

    public init(address: IPAddress, prefixLength: Int? = nil) {
        self.address = address
        self.prefixLength = prefixLength
    }

    public var isIPv4: Bool { address.isIPv4 }
}

public struct NetworkInterface: Sendable, Hashable {
    public var name: String
    public var index: UInt32
    public var flags: InterfaceFlags
    public var functionalType: InterfaceFunctionalType
    public var addresses: [InterfaceAddress]

    public init(
        name: String, index: UInt32, flags: InterfaceFlags,
        functionalType: InterfaceFunctionalType, addresses: [InterfaceAddress]
    ) {
        self.name = name
        self.index = index
        self.flags = flags
        self.functionalType = functionalType
        self.addresses = addresses
    }

    public var isUp: Bool { flags.contains(.up) }

    public var surveyEntry: InterfaceSurveyEntry {
        InterfaceSurveyEntry(
            name: name, index: index, functionalType: functionalType.rawValue, flags: flags.names,
            addresses: addresses.map { a in a.prefixLength.map { "\(a.address)/\($0)" } ?? a.address.description }
        )
    }
}

public enum InterfaceInventory {
    /// Every interface with its addresses, flags and functional type, sorted by name. Empty if `getifaddrs` fails.
    public static func snapshot() -> [NetworkInterface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var byName: [String: NetworkInterface] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let name = String(cString: entry.pointee.ifa_name)
            if byName[name] == nil {
                byName[name] = NetworkInterface(
                    name: name, index: if_nametoindex(name), flags: InterfaceFlags(rawValue: entry.pointee.ifa_flags),
                    functionalType: .query(interfaceNamed: name), addresses: []
                )
            }
            guard let sa = entry.pointee.ifa_addr, let address = ipAddress(from: sa) else { continue }
            let prefix = entry.pointee.ifa_netmask.flatMap { ipAddress(from: $0, isNetmask: true) }.map(prefixLength(ofMask:))
            byName[name]?.addresses.append(InterfaceAddress(address: address, prefixLength: prefix))
        }
        return byName.values.sorted { $0.name < $1.name }
    }

    /// Heuristic for iOS Personal Hotspot: the system raises a `bridge*` interface with an IPv4 address while sharing.
    /// Not verified on a device yet; the phone reports it as a warning, not as ground truth.
    public static func isHotspotActive(_ interfaces: [NetworkInterface]) -> Bool {
        interfaces.contains { iface in
            iface.name.hasPrefix("bridge") && iface.isUp && iface.addresses.contains { a in
                guard case .v4(let v4) = a.address else { return false }
                return AddressClass.classify(v4) == .privateUse
            }
        }
    }

    public static func survey(_ interfaces: [NetworkInterface] = snapshot()) -> SurveyResponse {
        SurveyResponse(interfaces: interfaces.map(\.surveyEntry), hotspotActive: isHotspotActive(interfaces))
    }

    // MARK: sockaddr decoding

    private static func ipAddress(from sa: UnsafeMutablePointer<sockaddr>, isNetmask: Bool = false) -> IPAddress? {
        switch Int32(sa.pointee.sa_family) {
        case AF_INET:
            return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in
                IPAddress(bytes: withUnsafeBytes(of: p.pointee.sin_addr) { Array($0) })
            }
        case AF_INET6:
            return sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in
                var bytes = withUnsafeBytes(of: p.pointee.sin6_addr) { Array($0) }
                // The kernel stores the scope id in bytes 2-3 of link-local addresses; it is not part of the address.
                if !isNetmask, bytes[0] == 0xfe, (bytes[1] & 0xc0) == 0x80 { bytes[2] = 0; bytes[3] = 0 }
                return IPAddress(bytes: bytes)
            }
        default:
            return nil
        }
    }

    private static func prefixLength(ofMask mask: IPAddress) -> Int {
        mask.bytes.reduce(0) { $0 + $1.nonzeroBitCount }
    }
}
