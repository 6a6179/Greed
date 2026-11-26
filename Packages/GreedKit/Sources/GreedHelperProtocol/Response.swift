import Foundation

public enum HelperMode: String, Codable, Sendable { case off, proxy, tunnel }

public enum RestoreReason: String, Codable, Sendable, CaseIterable {
    /// Socket EOF: the app quit, crashed or was killed.
    case clientDisconnected = "client-disconnected"
    /// 60 s without a ping: the app is hung.
    case pingTimeout = "ping-timeout"
    case engineExited = "engine-exited"
    case sigterm
    /// The client's pid no longer owns the loopback listener the proxy or tunnel points at.
    case portOwnershipLost = "port-ownership-lost"
    /// Journal replay when a helper starts without a client.
    case bootRecovery = "boot-recovery"
    /// The app asked (restore, proxy.disable, tunnel.down, uninstall).
    case requested
    /// An enable or up that failed part-way and was rolled back.
    case startFailed = "start-failed"

    /// True when the helper acted on its own and the app should say so.
    public var isAutomatic: Bool { self != .requested }
}

public struct ServiceRef: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct RestoreReport: Codable, Equatable, Sendable {
    public var proxyRestored: [ServiceRef] = []
    /// Services the user changed after Greed wrote them. Greed leaves them alone and says so.
    public var proxyLeftAlone: [ServiceRef] = []
    public var proxyMissing: [ServiceRef] = []
    public var tunnelTornDown = false
    public var staleStateRemoved: [String] = []
    public var errors: [String] = []

    public init() {}

    public var isEmpty: Bool {
        proxyRestored.isEmpty && proxyLeftAlone.isEmpty && proxyMissing.isEmpty && !tunnelTornDown && staleStateRemoved.isEmpty && errors.isEmpty
    }
}

public struct RestoreRecord: Codable, Equatable, Sendable {
    public var reason: RestoreReason
    /// ISO 8601, UTC.
    public var at: String
    public var report: RestoreReport

    public init(reason: RestoreReason, at: String, report: RestoreReport) {
        self.reason = reason
        self.at = at
        self.report = report
    }
}

public struct ConflictReport: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Another utun carries the unscoped default route.
        case foreignDefaultRoute = "foreign-default-route"
        /// The first resolver is not Greed's.
        case foreignResolver = "foreign-resolver"
    }

    public var kind: Kind
    public var interface: String?
    /// "Tailscale" when it can be told, otherwise nil.
    public var culprit: String?
    public var detail: String

    public init(kind: Kind, interface: String?, culprit: String?, detail: String) {
        self.kind = kind
        self.interface = interface
        self.culprit = culprit
        self.detail = detail
    }
}

public struct JournalStatus: Codable, Equatable, Sendable {
    public var present: Bool
    public var serviceCount: Int
    public init(present: Bool, serviceCount: Int) {
        self.present = present
        self.serviceCount = serviceCount
    }
}

public struct TunnelVerification: Codable, Equatable, Sendable {
    public var primaryServiceIsGreed: Bool
    public var firstResolverIsGreed: Bool
    public var publicRouteUsesTunnel: Bool
    public var ok: Bool { primaryServiceIsGreed && firstResolverIsGreed && publicRouteUsesTunnel }
    public init(primaryServiceIsGreed: Bool, firstResolverIsGreed: Bool, publicRouteUsesTunnel: Bool) {
        self.primaryServiceIsGreed = primaryServiceIsGreed
        self.firstResolverIsGreed = firstResolverIsGreed
        self.publicRouteUsesTunnel = publicRouteUsesTunnel
    }
}

public struct HelperState: Codable, Equatable, Sendable {
    public var mode: HelperMode
    public var tunnelInterface: String?
    public var socksPort: Int?
    public var journal: JournalStatus
    public var conflicts: [ConflictReport]
    /// The last time the helper restored on its own, or at the app's request. Memory only: it does not survive a
    /// helper restart.
    public var lastRestore: RestoreRecord?
    public var verification: TunnelVerification?

    public init(
        mode: HelperMode, tunnelInterface: String? = nil, socksPort: Int? = nil, journal: JournalStatus,
        conflicts: [ConflictReport] = [], lastRestore: RestoreRecord? = nil, verification: TunnelVerification? = nil
    ) {
        self.mode = mode
        self.tunnelInterface = tunnelInterface
        self.socksPort = socksPort
        self.journal = journal
        self.conflicts = conflicts
        self.lastRestore = lastRestore
        self.verification = verification
    }
}

public struct HelperResult: Codable, Equatable, Sendable {
    public var helperVersion: String?
    public var protocolMajor: Int?
    /// For `hello`: whether the client's major version matches, i.e. whether enable/up will be accepted.
    public var compatible: Bool?
    public var state: HelperState?
    public var restore: RestoreReport?

    public init(helperVersion: String? = nil, protocolMajor: Int? = nil, compatible: Bool? = nil, state: HelperState? = nil, restore: RestoreReport? = nil) {
        self.helperVersion = helperVersion
        self.protocolMajor = protocolMajor
        self.compatible = compatible
        self.state = state
        self.restore = restore
    }
}

public struct HelperErrorBody: Codable, Equatable, Sendable {
    public var code: HelperErrorCode
    public var message: String
    /// Filled for `conflict` and `verify-failed` so the app can name the culprit.
    public var conflicts: [ConflictReport]?
    public var verification: TunnelVerification?

    public init(code: HelperErrorCode, message: String, conflicts: [ConflictReport]? = nil, verification: TunnelVerification? = nil) {
        self.code = code
        self.message = message
        self.conflicts = conflicts
        self.verification = verification
    }
}

public struct HelperResponse: Codable, Equatable, Sendable {
    public var id: Int?
    public var ok: Bool
    public var result: HelperResult?
    public var error: HelperErrorBody?

    public init(id: Int?, result: HelperResult) {
        self.id = id
        self.ok = true
        self.result = result
    }

    public init(id: Int?, error: HelperErrorBody) {
        self.id = id
        self.ok = false
        self.error = error
    }

    public func encodedFrame() throws -> Data {
        try HelperFraming.encode(try JSONEncoder().encode(self))
    }

    public static func decode(_ body: Data) throws -> HelperResponse {
        do {
            return try JSONDecoder().decode(HelperResponse.self, from: body)
        } catch {
            throw HelperProtocolError(.badFrame, "response is not valid")
        }
    }
}
