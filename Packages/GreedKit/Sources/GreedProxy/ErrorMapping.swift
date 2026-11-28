import Foundation
import Darwin
import GreedProtocol
import Network

/// Turns what Network.framework reports into the failure vocabulary of the wire replies.
/// Network.framework reports refusals, DNS failures and a missing path all as `.waiting`, so the reason a path is
/// unsatisfied matters as much as the error.
public enum ConnectErrorMapper {
    public static func failure(for error: NWError?, unsatisfiedReason: NWPath.UnsatisfiedReason?) -> ConnectFailure {
        if let reason = unsatisfiedReason {
            switch reason {
            case .cellularDenied: return .cellularUnavailable
            case .wifiDenied, .vpnInactive: return .networkUnreachable
            case .localNetworkDenied: return .policyDenied
            case .notAvailable: break
            @unknown default: break
            }
        }
        guard let error else { return unsatisfiedReason == .notAvailable ? .networkUnreachable : .general }
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: return .refused
            case .ENETUNREACH, .ENETDOWN: return .networkUnreachable
            case .EHOSTUNREACH, .EHOSTDOWN: return .hostUnreachable
            case .ETIMEDOUT: return .timedOut
            case .ECONNRESET, .ECONNABORTED: return .refused
            default: return .general
            }
        case .dns: return .dnsFailure
        default: return .general
        }
    }

    /// Text form used in `CellularStatus.unsatisfiedReason`.
    public static func text(for reason: NWPath.UnsatisfiedReason) -> String {
        switch reason {
        case .notAvailable: "notAvailable"
        case .cellularDenied: "cellularDenied"
        case .wifiDenied: "wifiDenied"
        case .localNetworkDenied: "localNetworkDenied"
        case .vpnInactive: "vpnInactive"
        @unknown default: "unknown"
        }
    }
}

extension IPAddress {
    /// The address behind a `NWEndpoint`, when it is a numeric host and port.
    init?(endpoint: NWEndpoint) {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let a): self.init(bytes: a.rawValue)
        case .ipv6(let a): self.init(bytes: a.rawValue)
        case .name: return nil
        @unknown default: return nil
        }
    }
}

extension NWEndpoint {
    /// The interface a link-local IPv6 endpoint is scoped to, by name. Nil for anything else, and when the endpoint names none.
    var ipv6ScopeInterfaceName: String? {
        guard case .hostPort(.ipv6(let a), _) = self else { return nil }
        return a.interface?.name
    }
}

extension NWEndpoint.Host {
    init(_ address: IPAddress) {
        switch address {
        case .v4(let a): self = .ipv4(Network.IPv4Address(Data(a.bytes))!)
        case .v6(let a): self = .ipv6(Network.IPv6Address(Data(a.bytes))!)
        }
    }
}
