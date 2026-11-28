import Foundation

// MARK: Strategy enums

public enum EgressPolicy: String, Codable, Sendable, CaseIterable {
    /// `requiredInterfaceType = .cellular` on outbound connections (device default).
    case cellularRequired
    case wifiProhibited
    /// Pin to the `NWInterface` found by a cellular path monitor.
    case cellularInterface
    /// No pinning; tests and the simulator.
    case systemDefault
}

public enum IPv4LiteralStrategy: String, Codable, Sendable, CaseIterable {
    case direct
    case pref64
    case gaiSynthesis
    /// Direct when the cellular path supports IPv4, NAT64 synthesis otherwise.
    case auto
}

public enum BindStrategy: String, Codable, Sendable, CaseIterable {
    /// Wildcard listener with cellular prohibited (device default).
    case wildcardNoCellular
    case wildcard
    /// `requiredInterfaceType = .loopback` (simulator and tests).
    case loopbackOnly
}

/// Whether a device on the phone's own network, such as the Mac on its hotspot, may use the proxy.
/// On the wire `on` is spelled "open", the word an older Mac already understands, so the cable keeps working across
/// versions. Decoding accepts every spelling any build has written and never throws: anything unknown is `off`.
public enum LanAccess: String, Codable, Sendable, CaseIterable {
    case off
    case on = "open"

    public init(from decoder: any Decoder) throws {
        let text = try? decoder.singleValueContainer().decode(String.self)
        switch text {
        case "open", "authenticated", "on": self = .on
        default: self = .off
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

public enum AudioVariant: String, Codable, Sendable, CaseIterable {
    case silence
    case lowNoise
}

// MARK: Keepalive

public enum KeepaliveLayer: String, Codable, Sendable, CaseIterable {
    case foregroundHold
    case silentAudio
    case location
}

public enum KeepaliveLayerPhase: String, Codable, Sendable, CaseIterable {
    case off
    case starting
    case running
    case interrupted
    case failed
    /// The layer cannot run here, for example because the signer stripped its background mode.
    case unavailable
}

public struct KeepaliveLayerStatus: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var phase: KeepaliveLayerPhase
    public var detail: String?
    public var interruptions: Int

    public init(enabled: Bool, phase: KeepaliveLayerPhase, detail: String? = nil, interruptions: Int = 0) {
        self.enabled = enabled
        self.phase = phase
        self.detail = detail
        self.interruptions = interruptions
    }

    public static let off = KeepaliveLayerStatus(enabled: false, phase: .off)
}

public struct KeepaliveStatus: Codable, Sendable, Equatable {
    public var foregroundHold: KeepaliveLayerStatus
    public var silentAudio: KeepaliveLayerStatus
    public var location: KeepaliveLayerStatus

    public init(
        foregroundHold: KeepaliveLayerStatus = .off,
        silentAudio: KeepaliveLayerStatus = .off,
        location: KeepaliveLayerStatus = .off
    ) {
        self.foregroundHold = foregroundHold
        self.silentAudio = silentAudio
        self.location = location
    }

    public subscript(layer: KeepaliveLayer) -> KeepaliveLayerStatus {
        switch layer {
        case .foregroundHold: foregroundHold
        case .silentAudio: silentAudio
        case .location: location
        }
    }
}

public struct KeepaliveConfig: Codable, Sendable, Equatable {
    public var foregroundHold: Bool
    /// Keep the screen on while charging (idle timer disabled).
    public var stayAwakeWhileCharging: Bool
    public var silentAudio: Bool
    public var location: Bool
    public var audioVariant: AudioVariant

    public init(
        foregroundHold: Bool = true, stayAwakeWhileCharging: Bool = true,
        silentAudio: Bool = true, location: Bool = true, audioVariant: AudioVariant = .silence
    ) {
        self.foregroundHold = foregroundHold
        self.stayAwakeWhileCharging = stayAwakeWhileCharging
        self.silentAudio = silentAudio
        self.location = location
        self.audioVariant = audioVariant
    }

    public static let allOff = KeepaliveConfig(
        foregroundHold: false, stayAwakeWhileCharging: false, silentAudio: false, location: false
    )
}

// MARK: Config

/// Test strategies. Changeable over the control API only while Lab mode is on (switched on the phone).
public struct LabConfig: Codable, Sendable, Equatable {
    public var egressPolicy: EgressPolicy
    public var ipv4LiteralStrategy: IPv4LiteralStrategy
    /// On `.ready`, fail closed unless the path's interface is cellular.
    public var verifyCellularOnReady: Bool
    public var keepalive: KeepaliveConfig

    public init(
        egressPolicy: EgressPolicy, ipv4LiteralStrategy: IPv4LiteralStrategy,
        verifyCellularOnReady: Bool, keepalive: KeepaliveConfig
    ) {
        self.egressPolicy = egressPolicy
        self.ipv4LiteralStrategy = ipv4LiteralStrategy
        self.verifyCellularOnReady = verifyCellularOnReady
        self.keepalive = keepalive
    }

    public static let deviceDefault = LabConfig(
        egressPolicy: .cellularRequired, ipv4LiteralStrategy: .auto,
        verifyCellularOnReady: true, keepalive: KeepaliveConfig()
    )

    /// Simulators have no cellular interface and no background-mode enforcement worth testing.
    public static let simulatorDefault = LabConfig(
        egressPolicy: .systemDefault, ipv4LiteralStrategy: .direct,
        verifyCellularOnReady: false, keepalive: .allOff
    )
}

/// Settings that decide who can use the proxy. They change only from the phone's own UI, never over the API.
public struct SecurityConfig: Codable, Sendable, Equatable {
    public var bindStrategy: BindStrategy
    public var lanAccess: LanAccess
    public var targetGuardEnabled: Bool

    public init(bindStrategy: BindStrategy, lanAccess: LanAccess, targetGuardEnabled: Bool) {
        self.bindStrategy = bindStrategy
        self.lanAccess = lanAccess
        self.targetGuardEnabled = targetGuardEnabled
    }

    private enum CodingKeys: String, CodingKey { case bindStrategy, lanAccess, targetGuardEnabled }

    /// A stored record with a missing or unreadable `lanAccess` reads as off (a fresh install gets the defaults below, which are on); it never costs the other two settings.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bindStrategy = try c.decode(BindStrategy.self, forKey: .bindStrategy)
        lanAccess = (try? c.decodeIfPresent(LanAccess.self, forKey: .lanAccess)) ?? .off
        targetGuardEnabled = try c.decode(Bool.self, forKey: .targetGuardEnabled)
    }

    public static let deviceDefault = SecurityConfig(bindStrategy: .wildcardNoCellular, lanAccess: .on, targetGuardEnabled: true)
    public static let simulatorDefault = SecurityConfig(bindStrategy: .loopbackOnly, lanAccess: .on, targetGuardEnabled: true)
}

public struct ConfigResponse: Codable, Sendable, Equatable {
    public var labMode: Bool
    public var lab: LabConfig
    public var security: SecurityConfig

    public init(labMode: Bool, lab: LabConfig, security: SecurityConfig) {
        self.labMode = labMode
        self.lab = lab
        self.security = security
    }
}

// MARK: Status

public enum AppState: String, Codable, Sendable, CaseIterable {
    case active, inactive, background, unknown
}

public enum ListenerState: String, Codable, Sendable, CaseIterable {
    case idle, starting, ready, failed, cancelled
}

public struct ListenerStatus: Codable, Sendable, Equatable {
    public var state: ListenerState
    public var bindStrategy: BindStrategy
    public var restarts: Int
    public var port: UInt16?
    public var lastError: String?

    public init(state: ListenerState, bindStrategy: BindStrategy, restarts: Int, port: UInt16? = nil, lastError: String? = nil) {
        self.state = state
        self.bindStrategy = bindStrategy
        self.restarts = restarts
        self.port = port
        self.lastError = lastError
    }
}

public struct SessionCounts: Codable, Sendable, Equatable {
    public var active: Int
    public var total: UInt64
    public var refused: UInt64
    /// Why connections were refused, keyed by `RefusalReason.rawValue`. Absent from a phone build that does not report
    /// it, and while nothing has been refused. Plain strings, so a reason one side does not know still decodes.
    public var refusedByReason: [String: UInt64]?
    /// The `targetGuard` refusals by what the target was, keyed by `AddressClass.rawValue` or `TargetGuard.Reason.key`.
    /// A closed set of words: never a host, an address or a port.
    public var guardRefusedByClass: [String: UInt64]?

    public init(
        active: Int, total: UInt64, refused: UInt64,
        refusedByReason: [String: UInt64]? = nil, guardRefusedByClass: [String: UInt64]? = nil
    ) {
        self.active = active
        self.total = total
        self.refused = refused
        self.refusedByReason = refusedByReason
        self.guardRefusedByClass = guardRefusedByClass
    }
}

public enum CellularPathStatus: String, Codable, Sendable, CaseIterable {
    case satisfied, unsatisfied, requiresConnection, unknown
}

public struct CellularStatus: Codable, Sendable, Equatable {
    public var status: CellularPathStatus
    /// Text form of `NWPath.UnsatisfiedReason`, for example `cellularDenied`.
    public var unsatisfiedReason: String?
    public var interfaceName: String?
    public var supportsIPv4: Bool
    public var supportsIPv6: Bool

    public init(
        status: CellularPathStatus, unsatisfiedReason: String? = nil, interfaceName: String? = nil,
        supportsIPv4: Bool, supportsIPv6: Bool
    ) {
        self.status = status
        self.unsatisfiedReason = unsatisfiedReason
        self.interfaceName = interfaceName
        self.supportsIPv4 = supportsIPv4
        self.supportsIPv6 = supportsIPv6
    }

    public static let unknown = CellularStatus(status: .unknown, supportsIPv4: false, supportsIPv6: false)
}

/// Body of `GET /greed/v1/status`. The Mac refuses a phone whose `apiVersion` differs from `Wire.apiVersion`.
/// `signingExpiry` is an ISO 8601 UTC timestamp: the earlier of the embedded provisioning profile's expiry and every
/// signing certificate's, null when there is no profile. `profileExpiry` and `certificateExpiry` are the two separate
/// dates (absent when unknown); an older reader ignores them.
/// `lastSuspensionGapSeconds` is null until a suspension has been seen.
public struct StatusResponse: Codable, Sendable, Equatable {
    public var apiVersion: Int
    public var appVersion: String
    public var gitSHA: String
    public var instanceID: String
    public var isSimulator: Bool
    public var uptimeSeconds: Double
    public var appState: AppState
    public var listener: ListenerStatus
    public var sessions: SessionCounts
    public var bytesUp: UInt64
    public var bytesDown: UInt64
    public var keepalive: KeepaliveStatus
    public var lastSuspensionGapSeconds: Double?
    public var suspensionCount: Int
    public var egressPolicy: EgressPolicy
    public var cellular: CellularStatus
    public var hotspotActive: Bool
    public var labMode: Bool
    public var lanAccess: LanAccess
    public var bundleID: String
    public var signingExpiry: String?
    public var backgroundModes: [String]
    public var profileExpiry: String?
    public var certificateExpiry: String?

    public init(
        apiVersion: Int = Wire.apiVersion, appVersion: String, gitSHA: String, instanceID: String,
        isSimulator: Bool, uptimeSeconds: Double, appState: AppState, listener: ListenerStatus,
        sessions: SessionCounts, bytesUp: UInt64, bytesDown: UInt64, keepalive: KeepaliveStatus,
        lastSuspensionGapSeconds: Double?, suspensionCount: Int, egressPolicy: EgressPolicy,
        cellular: CellularStatus, hotspotActive: Bool, labMode: Bool, lanAccess: LanAccess,
        bundleID: String, signingExpiry: String?, backgroundModes: [String],
        profileExpiry: String? = nil, certificateExpiry: String? = nil
    ) {
        self.apiVersion = apiVersion
        self.appVersion = appVersion
        self.gitSHA = gitSHA
        self.instanceID = instanceID
        self.isSimulator = isSimulator
        self.uptimeSeconds = uptimeSeconds
        self.appState = appState
        self.listener = listener
        self.sessions = sessions
        self.bytesUp = bytesUp
        self.bytesDown = bytesDown
        self.keepalive = keepalive
        self.lastSuspensionGapSeconds = lastSuspensionGapSeconds
        self.suspensionCount = suspensionCount
        self.egressPolicy = egressPolicy
        self.cellular = cellular
        self.hotspotActive = hotspotActive
        self.labMode = labMode
        self.lanAccess = lanAccess
        self.bundleID = bundleID
        self.signingExpiry = signingExpiry
        self.backgroundModes = backgroundModes
        self.profileExpiry = profileExpiry
        self.certificateExpiry = certificateExpiry
    }

    private enum CodingKeys: String, CodingKey {
        case apiVersion, appVersion, gitSHA, instanceID, isSimulator, uptimeSeconds, appState, listener, sessions
        case bytesUp, bytesDown, keepalive, lastSuspensionGapSeconds, suspensionCount, egressPolicy, cellular
        case hotspotActive, labMode, lanAccess, bundleID, signingExpiry, backgroundModes, profileExpiry, certificateExpiry
    }

    /// Writes explicit nulls for the two optional top-level fields so the key is always present.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(apiVersion, forKey: .apiVersion)
        try c.encode(appVersion, forKey: .appVersion)
        try c.encode(gitSHA, forKey: .gitSHA)
        try c.encode(instanceID, forKey: .instanceID)
        try c.encode(isSimulator, forKey: .isSimulator)
        try c.encode(uptimeSeconds, forKey: .uptimeSeconds)
        try c.encode(appState, forKey: .appState)
        try c.encode(listener, forKey: .listener)
        try c.encode(sessions, forKey: .sessions)
        try c.encode(bytesUp, forKey: .bytesUp)
        try c.encode(bytesDown, forKey: .bytesDown)
        try c.encode(keepalive, forKey: .keepalive)
        try c.encode(lastSuspensionGapSeconds, forKey: .lastSuspensionGapSeconds)
        try c.encode(suspensionCount, forKey: .suspensionCount)
        try c.encode(egressPolicy, forKey: .egressPolicy)
        try c.encode(cellular, forKey: .cellular)
        try c.encode(hotspotActive, forKey: .hotspotActive)
        try c.encode(labMode, forKey: .labMode)
        try c.encode(lanAccess, forKey: .lanAccess)
        try c.encode(bundleID, forKey: .bundleID)
        try c.encode(signingExpiry, forKey: .signingExpiry)
        try c.encode(backgroundModes, forKey: .backgroundModes)
        try c.encodeIfPresent(profileExpiry, forKey: .profileExpiry)
        try c.encodeIfPresent(certificateExpiry, forKey: .certificateExpiry)
    }
}

// MARK: Other control bodies

public struct PingResponse: Codable, Sendable, Equatable {
    public var ok: Bool
    public var apiVersion: Int
    public var seq: UInt64
    public var uptimeNanos: UInt64

    public init(ok: Bool = true, apiVersion: Int = Wire.apiVersion, seq: UInt64, uptimeNanos: UInt64) {
        self.ok = ok
        self.apiVersion = apiVersion
        self.seq = seq
        self.uptimeNanos = uptimeNanos
    }
}

public struct TimeResponse: Codable, Sendable, Equatable {
    /// Clock that keeps counting while the device sleeps.
    public var continuousNanos: UInt64
    /// Clock that stops while the device sleeps.
    public var suspendingNanos: UInt64
    public var wallClock: String

    public init(continuousNanos: UInt64, suspendingNanos: UInt64, wallClock: String) {
        self.continuousNanos = continuousNanos
        self.suspendingNanos = suspendingNanos
        self.wallClock = wallClock
    }
}

public struct MarkRequest: Codable, Sendable, Equatable {
    public var label: String

    public init(label: String) { self.label = label }
}

public struct InterfaceSurveyEntry: Codable, Sendable, Equatable {
    public var name: String
    public var index: UInt32
    /// `unknown`, `loopback`, `wired`, `wifi`, `cellular`, `awdl` or `other`.
    public var functionalType: String
    public var flags: [String]
    public var addresses: [String]

    public init(name: String, index: UInt32, functionalType: String, flags: [String], addresses: [String]) {
        self.name = name
        self.index = index
        self.functionalType = functionalType
        self.flags = flags
        self.addresses = addresses
    }
}

public struct SurveyResponse: Codable, Sendable, Equatable {
    public var interfaces: [InterfaceSurveyEntry]
    public var hotspotActive: Bool

    public init(interfaces: [InterfaceSurveyEntry], hotspotActive: Bool) {
        self.interfaces = interfaces
        self.hotspotActive = hotspotActive
    }
}

public struct ErrorResponse: Codable, Sendable, Equatable {
    public var error: String
    public var detail: String?

    public init(error: String, detail: String? = nil) {
        self.error = error
        self.detail = detail
    }
}

// MARK: JSON

public enum GreedJSON {
    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }

    public static func decoder() -> JSONDecoder { JSONDecoder() }

    public static func encode<T: Encodable>(_ value: T) throws -> [UInt8] {
        Array(try encoder().encode(value))
    }

    public static func decode<T: Decodable>(_ type: T.Type, from bytes: some Sequence<UInt8>) throws -> T {
        try decoder().decode(type, from: Data(bytes))
    }
}

// MARK: IPAddress coding

extension IPAddress: Codable {
    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let ip = IPAddress(string: text, allowZone: true) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not an IP address: \(text)"))
        }
        self = ip
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(description)
    }
}
