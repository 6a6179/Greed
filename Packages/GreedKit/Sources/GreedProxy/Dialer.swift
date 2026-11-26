import Foundation
import GreedProtocol
import Network

/// One address to try. Several can be queued for a single target (a NAT64-synthesised address, then the literal).
public struct DialAttempt: Sendable, Equatable {
    public var host: NWEndpoint.Host
    public var label: String

    public init(host: NWEndpoint.Host, label: String) {
        self.host = host
        self.label = label
    }
}

public struct DialRequest: Sendable {
    public var target: Target
    public var attempts: [DialAttempt]
    public var egress: EgressPolicy
    /// The interface found by the cellular path monitor; only used by `.cellularInterface`.
    public var cellularInterface: NWInterface?
    /// Fail closed on `.ready` unless the path actually uses cellular.
    public var verifyCellularOnReady: Bool
    public var connectTimeout: Double
    /// Budget for every attempt except the last, so a dead synthesised address does not eat the whole timeout.
    public var firstAttemptTimeout: Double

    public init(
        target: Target, attempts: [DialAttempt], egress: EgressPolicy, cellularInterface: NWInterface? = nil,
        verifyCellularOnReady: Bool, connectTimeout: Double, firstAttemptTimeout: Double = 4
    ) {
        self.target = target
        self.attempts = attempts
        self.egress = egress
        self.cellularInterface = cellularInterface
        self.verifyCellularOnReady = verifyCellularOnReady
        self.connectTimeout = connectTimeout
        self.firstAttemptTimeout = firstAttemptTimeout
    }
}

public struct DialInfo: Sendable, Equatable {
    /// Where the connection actually went. The engine checks it against the target guard before any reply.
    public var remoteAddress: GreedProtocol.IPAddress?
    public var interfaceName: String?
    public var interfaceType: String?
    public var attemptLabel: String

    public init(remoteAddress: GreedProtocol.IPAddress?, interfaceName: String? = nil, interfaceType: String? = nil, attemptLabel: String = "direct") {
        self.remoteAddress = remoteAddress
        self.interfaceName = interfaceName
        self.interfaceType = interfaceType
        self.attemptLabel = attemptLabel
    }
}

public enum DialOutcome: Sendable {
    /// A connection in the `.ready` state, started on the engine's queue.
    case connected(NWConnection, DialInfo)
    case failed(ConnectFailure, detail: String?)
}

public protocol DialHandle: Sendable {
    /// Abandons the dial. No completion follows. Call on the engine's queue.
    func cancel()
}

/// Opens upstream connections for the engine. Injected so tests can fake failures, including `.waiting`.
/// `completion` must be called exactly once (unless the handle is cancelled), on `queue`.
public protocol Dialer: Sendable {
    func dial(
        _ request: DialRequest,
        queue: DispatchSerialQueue,
        completion: @escaping @Sendable (DialOutcome) -> Void
    ) -> any DialHandle
}

/// Decides which addresses to try for an IPv4 literal. Names and IPv6 literals always go straight through.
public enum DialPlanner {
    public enum SynthesisMethod: Sendable, Equatable {
        /// RFC 7050 prefix learned from `ipv4only.arpa`, then RFC 6052 arithmetic.
        case pref64
        /// Ask the system resolver to synthesise an IPv6 address for the literal.
        case gai
    }

    /// Methods to try, in order, before falling back to the literal. Empty means dial the literal directly.
    /// Private and link-local literals are never synthesised: wrapping them in a NAT64 prefix would send an internal
    /// address to the carrier.
    public static func synthesisMethods(
        for target: Target, strategy: IPv4LiteralStrategy, egress: EgressPolicy, supportsIPv4: Bool
    ) -> [SynthesisMethod] {
        guard case .ip(.v4(let v4)) = target.host else { return [] }
        let cls = AddressClass.classify(v4)
        guard cls == .global || cls == .documentation else { return [] }
        switch strategy {
        case .direct: return []
        case .pref64: return [.pref64]
        case .gaiSynthesis: return [.gai]
        case .auto:
            // Cellular state is irrelevant when the connection is not pinned to cellular.
            if egress == .systemDefault || supportsIPv4 { return [] }
            return [.pref64, .gai]
        }
    }

    public static func attempts(for target: Target, synthesized: [GreedProtocol.IPv6Address]) -> [DialAttempt] {
        switch target.host {
        case .domain(let name):
            return [DialAttempt(host: .name(name, nil), label: "name")]
        case .ip(let ip):
            var out = synthesized.map { DialAttempt(host: NWEndpoint.Host(.v6($0)), label: "nat64") }
            out.append(DialAttempt(host: NWEndpoint.Host(ip), label: "direct"))
            return out
        }
    }
}
