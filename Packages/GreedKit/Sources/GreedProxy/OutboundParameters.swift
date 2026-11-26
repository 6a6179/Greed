import Foundation
import GreedProtocol
import Network

public enum OutboundParametersError: Error, Sendable, Equatable {
    /// `cellularInterface` egress was requested but the cellular path monitor has found no interface.
    case cellularInterfaceUnavailable
}

/// Parameters for connections the proxy dials. The egress pin is set here and never on listener parameters,
/// so inbound traffic from the Mac keeps using the USB link while outbound traffic leaves over cellular.
public enum OutboundParameters {
    public static func make(
        egress: EgressPolicy,
        cellularInterface: NWInterface?,
        connectTimeout: Double,
        tls: Bool = false
    ) throws -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableFastOpen = false
        tcp.connectionTimeout = max(1, Int(connectTimeout.rounded(.up)))
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 300
        tcp.keepaliveInterval = 30
        tcp.keepaliveCount = 4

        let params = NWParameters(tls: tls ? NWProtocolTLS.Options() : nil, tcp: tcp)
        // A Wi-Fi proxy or PAC file configured on the phone must never be applied to relayed traffic.
        params.preferNoProxies = true
        params.multipathServiceType = .disabled

        switch egress {
        case .cellularRequired:
            params.requiredInterfaceType = .cellular
        case .wifiProhibited:
            params.prohibitedInterfaceTypes = [.wifi, .wiredEthernet, .loopback, .other]
        case .cellularInterface:
            guard let cellularInterface else { throw OutboundParametersError.cellularInterfaceUnavailable }
            params.requiredInterface = cellularInterface
        case .systemDefault:
            break
        }
        return params
    }
}

/// Parameters for the proxy's own listener. Cellular is only ever prohibited here, never required.
public enum ListenerParameters {
    public static func make(bind: BindStrategy, allowLocalEndpointReuse: Bool) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        // A Mac that vanished is noticed in about a minute at no radio cost.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 3

        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = allowLocalEndpointReuse
        switch bind {
        case .wildcardNoCellular: params.prohibitedInterfaceTypes = [.cellular]
        case .wildcard: break
        case .loopbackOnly: params.requiredInterfaceType = .loopback
        }
        return params
    }
}
