import Foundation
import GreedProtocol

enum Fmt {
    private static func size(_ n: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .binary
        f.allowsNonnumericFormatting = false
        return f.string(fromByteCount: n)
    }

    static func bytes(_ n: UInt64) -> String { size(Int64(clamping: n)) }

    static func rate(_ bytesPerSecond: Double) -> String { size(Int64(bytesPerSecond.rounded())) + "/s" }

    static func duration(_ seconds: Double) -> String {
        let total = Int(max(seconds, 0))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 { return "\(h) h \(m) min" }
        if m > 0 { return "\(m) min \(s) s" }
        return "\(s) s"
    }

    static func clock(_ seconds: Double) -> String {
        let total = Int(max(seconds, 0))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

extension EgressPolicy {
    var title: String {
        switch self {
        case .cellularRequired: "Cellular only"
        case .wifiProhibited: "Anything but Wi-Fi"
        case .cellularInterface: "Pin to cellular interface"
        case .systemDefault: "System default"
        }
    }
}

extension IPv4LiteralStrategy {
    var title: String {
        switch self {
        case .direct: "Direct"
        case .pref64: "NAT64 prefix"
        case .gaiSynthesis: "System synthesis"
        case .auto: "Automatic"
        }
    }
}

extension BindStrategy {
    var title: String {
        switch self {
        case .wildcardNoCellular: "All interfaces except cellular"
        case .wildcard: "All interfaces"
        case .loopbackOnly: "This device only"
        }
    }
}

extension LanAccess {
    var title: String {
        switch self {
        case .off: "Off"
        case .authenticated: "With token"
        case .open: "Open for 1 hour"
        }
    }
}

extension AudioVariant {
    var title: String {
        switch self {
        case .silence: "Silence"
        case .lowNoise: "Very quiet noise"
        }
    }
}

extension KeepaliveLayerPhase {
    var title: String {
        switch self {
        case .off: "Off"
        case .starting: "Starting"
        case .running: "Running"
        case .interrupted: "Interrupted"
        case .failed: "Failed"
        case .unavailable: "Unavailable"
        }
    }
}
