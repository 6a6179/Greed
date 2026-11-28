#if os(macOS)
import Foundation
import GreedMacNet
import GreedProtocol
import GreedSupport

/// One way of finding phone candidates. Sources are consulted in the contract's order and never hard-code an address.
public protocol CandidateSource: Sendable {
    func candidates() async -> [LinkCandidate]
}

/// This Mac's interfaces, injectable so discovery can be tested without a network.
public protocol MacInterfaceTable: Sendable {
    func interfaces() -> [NetworkInterface]
}

public struct SystemInterfaceTable: MacInterfaceTable {
    public init() {}
    public func interfaces() -> [NetworkInterface] { InterfaceInventory.snapshot() }
}

enum InterfaceRules {
    /// Interfaces that can never lead to a phone on the LAN: loopback, tunnels, and Apple's peer-to-peer links.
    static func isNeverALan(_ name: String) -> Bool {
        ["lo", "utun", "awdl", "llw", "ap", "gif", "stf", "anpi", "ipsec", "ppp"].contains { prefix in
            name.hasPrefix(prefix) && name.dropFirst(prefix.count).allSatisfy(\.isNumber)
        }
    }

    /// The interface whose subnet contains `address`, if exactly one candidate interface does.
    static func interface(reaching address: IPAddress, in table: [NetworkInterface]) -> String? {
        for iface in table where iface.isUp && !isNeverALan(iface.name) {
            for local in iface.addresses {
                guard let prefix = local.prefixLength, sameSubnet(local.address, address, prefix: prefix), local.address != address else { continue }
                return iface.name
            }
        }
        return nil
    }

    static func sameSubnet(_ a: IPAddress, _ b: IPAddress, prefix: Int) -> Bool {
        let x = a.bytes, y = b.bytes
        guard x.count == y.count, prefix >= 0, prefix <= x.count * 8 else { return false }
        let whole = prefix / 8
        if x[..<whole] != y[..<whole] { return false }
        let rest = prefix % 8
        if rest == 0 { return true }
        let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - rest))
        return x[whole] & mask == y[whole] & mask
    }

    static func strippedZone(_ text: String) -> String {
        text.firstIndex(of: "%").map { String(text[..<$0]) } ?? text
    }
}

/// (1) The default routers the Mac already uses, read from the dynamic store without writing anything. On a hotspot the
/// phone is the router, so this finds it without knowing any address in advance.
public struct RouterCandidateSource: CandidateSource {
    public var store: any DynamicStoring
    public var port: UInt16

    public init(store: any DynamicStoring, port: UInt16 = Wire.phoneProxyPort) {
        self.store = store
        self.port = port
    }

    public func candidates() async -> [LinkCandidate] {
        var primary: String?
        if let global = try? store.value(forKey: "State:/Network/Global/IPv4")?.dictValue {
            primary = global["PrimaryService"]?.stringValue
        }
        var services: [String] = []
        for family in ["IPv4", "IPv6"] {
            let pattern = "State:/Network/Service/[^/]+/\(family)"
            for key in (try? store.keys(matching: pattern)) ?? [] {
                let id = key.split(separator: "/").dropFirst(3).first.map(String.init) ?? ""
                services.append(id)
            }
        }
        // The primary service first, then the rest in a stable order, IPv4 before IPv6 within a service.
        var ordered = Array(Set(services)).sorted()
        if let primary, let index = ordered.firstIndex(of: primary) {
            ordered.remove(at: index)
            ordered.insert(primary, at: 0)
        }
        var out: [LinkCandidate] = []
        for id in ordered {
            for family in ["IPv4", "IPv6"] {
                guard let dict = try? store.value(forKey: "State:/Network/Service/\(id)/\(family)")?.dictValue,
                      let router = dict["Router"]?.stringValue, let interface = dict["InterfaceName"]?.stringValue,
                      !InterfaceRules.isNeverALan(interface) else { continue }
                out.append(LinkCandidate(host: InterfaceRules.strippedZone(router), interface: interface, origin: .defaultRouter, port: port))
            }
        }
        return out
    }
}

/// The real dynamic store, opened per call so a dead session never lingers.
public struct SystemRouterSource: CandidateSource {
    public init() {}

    public func candidates() async -> [LinkCandidate] {
        guard let store = try? SCDynamicStoreBackend(name: "app.greed.link") else { return [] }
        return await RouterCandidateSource(store: store).candidates()
    }
}

/// (2) Addresses the phone listed for itself over USB, matched to the Mac interface that is on the same subnet.
/// Addresses on the phone's own Wi-Fi interface are left out: the phone refuses peers that come in over its joined Wi-Fi,
/// so dialling one only makes it count refusals. (The bypass check still sees them all; only the dials are filtered.)
public struct UsbLearnedCandidateSource: CandidateSource {
    public var addresses: [PhoneAddress]
    public var table: any MacInterfaceTable
    public var port: UInt16

    public init(addresses: [PhoneAddress], table: any MacInterfaceTable = SystemInterfaceTable(), port: UInt16 = Wire.phoneProxyPort) {
        self.addresses = addresses
        self.table = table
        self.port = port
    }

    public func candidates() async -> [LinkCandidate] {
        let interfaces = table.interfaces()
        var out: [LinkCandidate] = []
        for entry in addresses where entry.interface != Wire.joinedWifiInterface {
            let text = InterfaceRules.strippedZone(entry.address)
            guard let address = IPAddress(string: text) else { continue }
            if case .v6(let v6) = address, AddressClass.classify(v6) == .linkLocal {
                // The zone the phone printed names the phone's own interface, which means nothing here: try each Mac interface that has a link-local address.
                for iface in interfaces where iface.isUp && !InterfaceRules.isNeverALan(iface.name) && iface.functionalType != .loopback {
                    let hasLinkLocal = iface.addresses.contains { a in
                        if case .v6(let x) = a.address { return AddressClass.classify(x) == .linkLocal }
                        return false
                    }
                    if hasLinkLocal { out.append(LinkCandidate(host: text, interface: iface.name, origin: .usbLearned, port: port)) }
                }
            } else if let name = InterfaceRules.interface(reaching: address, in: interfaces) {
                out.append(LinkCandidate(host: text, interface: name, origin: .usbLearned, port: port))
            }
        }
        return out
    }
}

/// (3) Entries the user typed: `host`, `host:port`, `host%iface`, `[v6%iface]:port`.
public struct ManualCandidateSource: CandidateSource {
    public var entries: [String]
    public var table: any MacInterfaceTable

    public init(entries: [String], table: any MacInterfaceTable = SystemInterfaceTable()) {
        self.entries = entries
        self.table = table
    }

    public static func parse(_ entry: String) -> (host: String, interface: String?, port: UInt16)? {
        var text = entry.trimmingCharacters(in: .whitespaces)
        var port = Wire.phoneProxyPort
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            let rest = text[text.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":"), let p = UInt16(rest.dropFirst()), p != 0 else { return nil }
                port = p
            }
            text = String(text[text.index(after: text.startIndex)..<close])
        } else if text.filter({ $0 == ":" }).count == 1 {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, let p = UInt16(parts[1]), p != 0 else { return nil }
            port = p
            text = String(parts[0])
        }
        var interface: String?
        if let percent = text.firstIndex(of: "%") {
            interface = String(text[text.index(after: percent)...])
            text = String(text[..<percent])
            if interface?.isEmpty != false { return nil }
        }
        guard IPAddress(string: text) != nil else { return nil }
        return (text, interface, port)
    }

    public func candidates() async -> [LinkCandidate] {
        let interfaces = table.interfaces()
        return entries.compactMap { entry in
            guard let parsed = Self.parse(entry), let address = IPAddress(string: parsed.host) else { return nil }
            // A manual entry without an interface is the one case that may use plain routing; prefer a bound one when it is obvious.
            let interface = parsed.interface ?? InterfaceRules.interface(reaching: address, in: interfaces)
            return LinkCandidate(host: parsed.host, interface: interface, origin: .manual, port: parsed.port)
        }
    }
}

/// Collects candidates from the sources in order, drops what can never be a phone on the LAN, and removes duplicates.
public struct LanDiscovery: Sendable {
    public var sources: [any CandidateSource]
    public var table: any MacInterfaceTable
    /// Tests reach a fake phone on loopback; the product never does.
    public var allowLoopback: Bool
    public var maximum: Int

    public init(sources: [any CandidateSource], table: any MacInterfaceTable = SystemInterfaceTable(), allowLoopback: Bool = false, maximum: Int = 8) {
        self.sources = sources
        self.table = table
        self.allowLoopback = allowLoopback
        self.maximum = maximum
    }

    /// The contract's order: default routers, then addresses learned over USB, then manual entries.
    public static func standard(
        store: any DynamicStoring, usbAddresses: [PhoneAddress], manual: [String], table: any MacInterfaceTable = SystemInterfaceTable(),
        allowLoopback: Bool = false
    ) -> LanDiscovery {
        LanDiscovery(
            sources: [RouterCandidateSource(store: store), UsbLearnedCandidateSource(addresses: usbAddresses, table: table), ManualCandidateSource(entries: manual, table: table)],
            table: table, allowLoopback: allowLoopback
        )
    }

    public func candidates() async -> [LinkCandidate] {
        let own = Set(table.interfaces().flatMap { $0.addresses.map { $0.address.description } })
        var seen = Set<LinkCandidate>()
        var out: [LinkCandidate] = []
        for source in sources {
            for candidate in await source.candidates() {
                guard let address = IPAddress(string: candidate.host) else { continue }
                let cls = PeerAdmission.classify(address)
                guard cls == .lan || (allowLoopback && cls == .loopback) else { continue }
                // The Mac's own address is never the phone.
                guard !own.contains(candidate.host) || cls == .loopback else { continue }
                let key = LinkCandidate(host: candidate.host, interface: candidate.interface, origin: .manual, port: candidate.port)
                guard seen.insert(key).inserted else { continue }
                out.append(candidate)
                if out.count >= maximum { return out }
            }
        }
        return out
    }
}
#endif
