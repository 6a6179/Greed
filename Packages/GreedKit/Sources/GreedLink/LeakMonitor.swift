#if os(macOS)
import Darwin
import Foundation
import GreedProtocol

/// Bytes per interface (received plus sent), by BSD name.
public protocol InterfaceCounterSource: Sendable {
    func counters() -> [String: UInt64]
}

/// 64-bit counters from the routing socket's interface list. `getifaddrs` would be simpler but its byte counters are
/// 32-bit and wrap after 4 GiB, which a leak check over a video call can reach.
public struct SystemInterfaceCounters: InterfaceCounterSource {
    public init() {}

    public func counters() -> [String: UInt64] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var length = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length > 0 else { return [:] }
        var buffer = [UInt8](repeating: 0, count: length)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &length, nil, 0) == 0 else { return [:] }
        var out: [String: UInt64] = [:]
        var offset = 0
        buffer.withUnsafeBytes { raw in
            while offset + MemoryLayout<if_msghdr>.size <= length {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                let size = Int(header.ifm_msglen)
                guard size > 0, offset + size <= length else { break }
                if Int32(header.ifm_type) == RTM_IFINFO2, size >= MemoryLayout<if_msghdr2>.size {
                    let info = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(info.ifm_index), &name) != nil {
                        out[String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)] = info.ifm_data.ifi_ibytes &+ info.ifm_data.ifi_obytes
                    }
                }
                offset += size
            }
        }
        return out
    }
}

/// "N MB bypassed Greed in the last 10 min": bytes on the hotspot-facing interface that Greed's own link does not account for.
///
/// All arithmetic is here and takes its inputs as values, so it is tested with made-up counters. The caller samples the
/// counters about every 5 s.
public struct BypassTracker: Sendable {
    public var window: Double
    /// Payload bytes become wire bytes once TCP, IP and link headers are added. This factor keeps Greed's own traffic from
    /// being counted as a bypass.
    public var wireOverhead: Double
    /// Per-sample slack for ARP, mDNS and keepalives on an otherwise idle interface.
    public var noiseBytes: UInt64

    private var previous: Sample?
    private var recorded: [(time: Double, bytes: UInt64)] = []

    private struct Sample: Sendable {
        var counters: [String: UInt64]
        var ownPayload: UInt64
    }

    public init(window: Double = 600, wireOverhead: Double = 1.15, noiseBytes: UInt64 = 8 * 1024) {
        self.window = window
        self.wireOverhead = wireOverhead
        self.noiseBytes = noiseBytes
    }

    /// - Parameters:
    ///   - watched: the hotspot-facing interfaces.
    ///   - ownPayloadTotal: cumulative bytes Greed's link has relayed (up plus down) over `ownInterface`.
    ///   - ownInterface: the watched interface Greed's own link uses, nil when Greed uses USB.
    public mutating func record(now: Double, counters: [String: UInt64], watched: Set<String>, ownPayloadTotal: UInt64, ownInterface: String?) {
        defer { previous = Sample(counters: counters, ownPayload: ownPayloadTotal) }
        recorded.removeAll { now - $0.time > window }
        guard let previous else { return }
        var total: UInt64 = 0
        var own: UInt64 = 0
        for name in watched {
            guard let after = counters[name], let before = previous.counters[name] else { continue }
            // A counter that went backwards means the interface was recreated; that sample says nothing.
            guard after >= before else { continue }
            let delta = after - before
            total &+= delta
            if name == ownInterface {
                let payload = ownPayloadTotal >= previous.ownPayload ? ownPayloadTotal - previous.ownPayload : 0
                own &+= UInt64(Double(payload) * wireOverhead)
            }
        }
        let excess = total > own ? total - own : 0
        if excess > noiseBytes { recorded.append((now, excess)) }
    }

    public func bypassedBytes(now: Double) -> UInt64 {
        recorded.filter { now - $0.time <= window }.reduce(0) { $0 &+ $1.bytes }
    }

    public mutating func reset() {
        previous = nil
        recorded = []
    }
}

public enum LeakWatch {
    /// Mac interfaces that face the phone's hotspot: where the default router is an address the phone lists for itself.
    /// (A hotspot makes the phone the router. No address is assumed, so this works whatever the carrier-side subnet is.)
    public static func hotspotInterfaces(routers: [LinkCandidate], phoneAddresses: [PairAddress]) -> Set<String> {
        let phone = Set(phoneAddresses.map { InterfaceRules.strippedZone($0.address) })
        return Set(routers.compactMap { router in phone.contains(router.host) ? router.interface : nil })
    }
}

public enum LinkWarningKind: String, Sendable, Codable, Equatable {
    /// The phone reports Personal Hotspot on.
    case hotspotActive
    /// Traffic on the hotspot-facing interface is not going through Greed.
    case hotspotBypass
    /// LAN fallback is on in the Mac but the phone refuses LAN clients.
    case lanNotArmed
}

public struct LinkWarning: Sendable, Codable, Equatable {
    public var kind: LinkWarningKind
    public var message: String

    public init(kind: LinkWarningKind, message: String) {
        self.kind = kind
        self.message = message
    }
}

public enum LinkWarnings {
    public static let bypassThresholdBytes: UInt64 = 1 << 20

    public static func compute(
        phone: StatusResponse?, link: LinkKind, lanEnabled: Bool, bypassedBytes: UInt64, bypassWindowMinutes: Int
    ) -> [LinkWarning] {
        var out: [LinkWarning] = []
        if let phone, phone.hotspotActive {
            let text = link == .lan
                ? "Personal Hotspot is on and this Mac reaches the phone over it. Apps that do not use Greed's proxy or tunnel use the same Wi-Fi directly and count as tethering."
                : "Personal Hotspot is on. If this Mac joins it (Instant Hotspot can join automatically when the phone is near), traffic on that Wi-Fi bypasses Greed and counts as tethering. Turn Personal Hotspot off, or turn off Instant Hotspot for this Mac."
            out.append(LinkWarning(kind: .hotspotActive, message: text))
        }
        if bypassedBytes >= bypassThresholdBytes {
            let mb = Double(bypassedBytes) / 1_048_576
            out.append(LinkWarning(
                kind: .hotspotBypass,
                message: String(format: "%.1f MB bypassed Greed in the last %d min on the interface facing the phone's hotspot.", mb, bypassWindowMinutes)
            ))
        }
        if lanEnabled, link == .usb, let phone, phone.lanAccess == .off {
            out.append(LinkWarning(kind: .lanNotArmed, message: "LAN fallback is on here but LAN access is off on the phone, so it cannot take over if USB is unplugged."))
        }
        return out
    }
}
#endif
