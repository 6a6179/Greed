import GreedProtocol
import GreedProxy

/// One public-IP measurement from one connection context.
public struct ContextProbe: Codable, Sendable, Equatable {
    /// `defaultRoute`, `cellularRequired`, `wifiProhibited` or `cellularInterface`.
    public var name: String
    public var policy: EgressPolicy
    /// Why the probe did not run, if it did not.
    public var skippedReason: String?
    public var result: PublicIPResult?
    /// An address of the interface the connection used, looked up by interface name afterwards.
    public var localAddress: String?
    /// The policy promises cellular, so any other interface type is a pin violation.
    public var expectsCellular: Bool
    public var violatesPin: Bool

    public init(
        name: String, policy: EgressPolicy, skippedReason: String? = nil, result: PublicIPResult? = nil,
        localAddress: String? = nil, expectsCellular: Bool, violatesPin: Bool
    ) {
        self.name = name
        self.policy = policy
        self.skippedReason = skippedReason
        self.result = result
        self.localAddress = localAddress
        self.expectsCellular = expectsCellular
        self.violatesPin = violatesPin
    }
}

/// Body of `POST /greed/v1/selftest`, and what the Diagnostics screen shows. It contains the phone's public IP
/// address on purpose: that is the evidence of which path carried the traffic.
public struct SelftestReport: Codable, Sendable, Equatable {
    public var apiVersion: Int
    /// ISO 8601 UTC.
    public var generatedAt: String
    public var durationSeconds: Double
    public var isSimulator: Bool
    public var egressPolicy: EgressPolicy
    public var cellular: CellularStatus
    public var radioTechnology: String?
    public var hotspotActive: Bool
    public var interfaces: [InterfaceSurveyEntry]
    public var contexts: [ContextProbe]
    /// Whether the default route and the cellular pin reported different public addresses. Nil when either is missing.
    public var defaultAndPinnedDiffer: Bool?
    public var nat64: NAT64Result?
    public var speed: SpeedResult?
    public var notes: [String]
    public var containsPublicIP: Bool

    public init(
        apiVersion: Int = Wire.apiVersion, generatedAt: String, durationSeconds: Double, isSimulator: Bool,
        egressPolicy: EgressPolicy, cellular: CellularStatus, radioTechnology: String?, hotspotActive: Bool,
        interfaces: [InterfaceSurveyEntry], contexts: [ContextProbe], defaultAndPinnedDiffer: Bool?,
        nat64: NAT64Result?, speed: SpeedResult?, notes: [String], containsPublicIP: Bool = true
    ) {
        self.apiVersion = apiVersion
        self.generatedAt = generatedAt
        self.durationSeconds = durationSeconds
        self.isSimulator = isSimulator
        self.egressPolicy = egressPolicy
        self.cellular = cellular
        self.radioTechnology = radioTechnology
        self.hotspotActive = hotspotActive
        self.interfaces = interfaces
        self.contexts = contexts
        self.defaultAndPinnedDiffer = defaultAndPinnedDiffer
        self.nat64 = nat64
        self.speed = speed
        self.notes = notes
        self.containsPublicIP = containsPublicIP
    }
}

public struct SelftestOptions: Sendable, Equatable {
    /// The speed test downloads tens of megabytes over cellular, so it is opt-in.
    public var includeSpeed = false
    public var probeTimeout: Double = 10
    /// Most the speed test downloads. The phone screen keeps the larger default; the control API asks for less.
    public var speedBytes = 25_000_000
    /// Longest the speed test runs. What it moved by then is reported, marked as stopped at the limit.
    public var speedSeconds: Double = 30

    public init(includeSpeed: Bool = false, probeTimeout: Double = 10, speedBytes: Int = 25_000_000, speedSeconds: Double = 30) {
        self.includeSpeed = includeSpeed
        self.probeTimeout = probeTimeout
        self.speedBytes = speedBytes
        self.speedSeconds = speedSeconds
    }

    public init(_ request: SelftestRequest) {
        self.init(includeSpeed: request.speed, speedBytes: request.speedBytes, speedSeconds: Double(request.speedSeconds))
    }
}

/// What the collector needs to know about the phone's current state.
public struct SelftestContext: Sendable, Equatable {
    public var egressPolicy: EgressPolicy
    public var cellular: CellularStatus
    public var isSimulator: Bool

    public init(egressPolicy: EgressPolicy, cellular: CellularStatus, isSimulator: Bool) {
        self.egressPolicy = egressPolicy
        self.cellular = cellular
        self.isSimulator = isSimulator
    }
}

public struct DiagnosticsEndpoints: Sendable, Equatable {
    public var publicIP: ProbeEndpoint
    /// Nil means the public download host, sized by the request. Tests aim it at a loopback origin.
    public var speed: ProbeEndpoint?

    public init(publicIP: ProbeEndpoint = .publicIP, speed: ProbeEndpoint? = nil) {
        self.publicIP = publicIP
        self.speed = speed
    }
}
