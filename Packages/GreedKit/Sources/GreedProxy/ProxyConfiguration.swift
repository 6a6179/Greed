import GreedProtocol

/// Numeric bounds the engine enforces. Defaults come from `Wire.Limits`; tests shorten the deadlines.
public struct ProxyLimits: Sendable, Equatable {
    public var sessionCap = Wire.Limits.sessionCap
    public var nonLoopbackSessionCap = Wire.Limits.nonLoopbackSessionCap
    public var handshakingCap = Wire.Limits.handshakingCap
    /// Connections over a cap are held just long enough to learn their protocol and answer with a matching failure.
    public var refusingCap = 64
    public var handshakeDeadline = Wire.Limits.handshakeDeadline
    public var connectTimeout = Wire.Limits.connectTimeout
    /// The system's own NAT64 synthesis (getaddrinfo) has no timer of its own; after this long the literal is dialled.
    public var synthesisTimeout: Double = 3
    public var lanAuthDeadline = Wire.Limits.lanAuthDeadline
    /// A control handler that never replies (a stuck selftest) is cut off after this long.
    public var controlDeadline: Double = 60
    /// No bytes either way for this long closes a relayed session.
    public var idleTimeout: Double = 900
    /// A half-closed session with no traffic is reaped sooner than a fully open one.
    public var halfClosedLinger: Double = 120
    /// How long a refused or finished connection may keep draining unread client bytes before it is cut.
    public var drainDeadline: Double = 2
    /// `LanAccess.open` lapses after this long. Not API-changeable; shortened only by tests.
    public var openLanLifetime = Wire.Limits.openLanLifetime
    /// Housekeeping period: deadlines, rates, heartbeat. Deadlines are accurate to one tick.
    public var tickInterval: Double = 1
    public var relayChunk = Wire.Limits.relayChunk

    public init() {}
}

public struct ProxyConfiguration: Sendable {
    /// 0 picks an ephemeral port, which the listener status reports once it is ready.
    public var port: UInt16
    public var lab: LabConfig
    public var security: SecurityConfig
    /// Random per install; mixed into the LAN challenge response and reported by `status`.
    public var instanceID: String
    /// Without a token the engine cannot authenticate LAN peers and refuses them even in `authenticated` mode.
    public var token: AuthToken?
    public var limits: ProxyLimits
    /// Set on the phone listener only; the Mac forwarder never enables it.
    public var allowLocalEndpointReuse: Bool

    public init(
        port: UInt16 = Wire.phoneProxyPort,
        lab: LabConfig = .deviceDefault,
        security: SecurityConfig = .deviceDefault,
        instanceID: String,
        token: AuthToken? = nil,
        limits: ProxyLimits = ProxyLimits(),
        allowLocalEndpointReuse: Bool = true
    ) {
        self.port = port
        self.lab = lab
        self.security = security
        self.instanceID = instanceID
        self.token = token
        self.limits = limits
        self.allowLocalEndpointReuse = allowLocalEndpointReuse
    }
}
