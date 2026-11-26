import Synchronization
import GreedProtocol

/// Why a connection was turned away before it became a session. Each case is counted separately.
public enum RefusalReason: String, Sendable, CaseIterable, Codable {
    case nonLocalPeer
    case lanAccessOff
    case spoofedLoopback
    case overCapacity
    case lanAuthFailed
    case lanAuthTimeout
    case handshakeTimeout
    case handshakeRejected
    case targetGuard
}

public struct EngineSnapshot: Sendable, Equatable {
    public var listener: ListenerStatus
    public var sessions: SessionCounts
    public var refusedByReason: [String: UInt64]
    /// Failed connect attempts by `ConnectFailure` name (sessions that were admitted but could not reach the target).
    public var dialFailures: [String: UInt64]
    /// Successful dials by the interface they used, the evidence for which cellular context carried the traffic.
    public var egressInterfaces: [String: UInt64]
    public var bytesUp: UInt64
    public var bytesDown: UInt64
    public var upBytesPerSecond: Double
    public var downBytesPerSecond: Double
    public var cellular: CellularStatus
    public var lab: LabConfig
    public var security: SecurityConfig
    public var uptimeSeconds: Double
    public var suspensionCount: Int
    public var deviceSleepCount: Int
    public var lastSuspensionGapSeconds: Double?
    /// Seconds until `LanAccess.open` lapses, nil unless it is currently on.
    public var openLanSecondsRemaining: Double?
    public var learnedNAT64Prefixes: [String]

    public init(
        listener: ListenerStatus, sessions: SessionCounts, refusedByReason: [String: UInt64] = [:],
        dialFailures: [String: UInt64] = [:], egressInterfaces: [String: UInt64] = [:], bytesUp: UInt64 = 0,
        bytesDown: UInt64 = 0, upBytesPerSecond: Double = 0, downBytesPerSecond: Double = 0, cellular: CellularStatus,
        lab: LabConfig, security: SecurityConfig, uptimeSeconds: Double, suspensionCount: Int = 0,
        deviceSleepCount: Int = 0, lastSuspensionGapSeconds: Double? = nil, openLanSecondsRemaining: Double? = nil,
        learnedNAT64Prefixes: [String] = []
    ) {
        self.listener = listener
        self.sessions = sessions
        self.refusedByReason = refusedByReason
        self.dialFailures = dialFailures
        self.egressInterfaces = egressInterfaces
        self.bytesUp = bytesUp
        self.bytesDown = bytesDown
        self.upBytesPerSecond = upBytesPerSecond
        self.downBytesPerSecond = downBytesPerSecond
        self.cellular = cellular
        self.lab = lab
        self.security = security
        self.uptimeSeconds = uptimeSeconds
        self.suspensionCount = suspensionCount
        self.deviceSleepCount = deviceSleepCount
        self.lastSuspensionGapSeconds = lastSuspensionGapSeconds
        self.openLanSecondsRemaining = openLanSecondsRemaining
        self.learnedNAT64Prefixes = learnedNAT64Prefixes
    }
}

public enum EngineEvent: Sendable, Equatable {
    case listener(ListenerStatus)
    case cellular(CellularStatus)
    /// The process was suspended or the device slept; the listener was rebuilt.
    case suspension(gapSeconds: Double, deviceSlept: Bool)
    case listenerRebuilt(reason: String)
    /// `LanAccess.open` timed out and was dropped to `off`; the phone UI must reflect it.
    case lanAccessLapsed
    /// A new `LabConfig` was applied over the control API.
    case labConfig(LabConfig)
    case warning(String)
}

public enum ProxyEngineError: Error, Sendable, Equatable {
    case alreadyStarted
}

/// Lets exactly one of several racing callbacks (reply, timeout, failure) conclude an operation.
final class ProbeFlag: Sendable {
    private let done = Mutex(false)

    func setOnce() -> Bool {
        done.withLock { done in
            if done { return false }
            done = true
            return true
        }
    }
}
