import Foundation
import GreedProtocol
import GreedSupport
import Synchronization

/// Fields of `StatusResponse` that only the app layer knows.
public struct PhoneStatusFields: Sendable, Equatable {
    public var appVersion: String
    public var gitSHA: String
    public var isSimulator: Bool
    public var appState: AppState
    public var keepalive: KeepaliveStatus
    public var hotspotActive: Bool
    public var bundleID: String
    public var signingExpiry: String?
    public var backgroundModes: [String]
    public var profileExpiry: String?
    public var certificateExpiry: String?

    public init(
        appVersion: String = "0", gitSHA: String = "unknown", isSimulator: Bool = false, appState: AppState = .unknown,
        keepalive: KeepaliveStatus = KeepaliveStatus(), hotspotActive: Bool = false, bundleID: String = "",
        signingExpiry: String? = nil, backgroundModes: [String] = [],
        profileExpiry: String? = nil, certificateExpiry: String? = nil
    ) {
        self.appVersion = appVersion
        self.gitSHA = gitSHA
        self.isSimulator = isSimulator
        self.appState = appState
        self.keepalive = keepalive
        self.hotspotActive = hotspotActive
        self.bundleID = bundleID
        self.signingExpiry = signingExpiry
        self.backgroundModes = backgroundModes
        self.profileExpiry = profileExpiry
        self.certificateExpiry = certificateExpiry
    }
}

/// Body of `GET /greed/v1/log`.
public struct LogResponse: Codable, Sendable, Equatable {
    public var entries: [LogEntry]
    /// Pass this as `since` on the next call to continue from here.
    public var lastSequence: UInt64

    public init(entries: [LogEntry], lastSequence: UInt64) {
        self.entries = entries
        self.lastSequence = lastSequence
    }
}

/// A complete control response chosen by the provider (selftest and export bodies are not defined by the engine).
public struct ControlResponse: Sendable, Equatable {
    public var status: Int
    public var contentType: String
    public var body: [UInt8]

    public init(status: Int = 200, contentType: String = Wire.controlContentType, body: [UInt8]) {
        self.status = status
        self.contentType = contentType
        self.body = body
    }
}

/// What the app layer supplies to the control router. Everything except `runSelftest` is called synchronously on the
/// engine's queue and must return quickly.
public protocol ControlProvider: Sendable {
    /// Whether Lab mode is on. `PUT /config` is refused with 403 while it is off.
    var labMode: Bool { get }
    func phoneStatus() -> PhoneStatusFields
    /// The router has applied `lab` to the engine; persist it and adjust keepalive layers.
    func labConfigApplied(_ lab: LabConfig)
    func recordMark(_ label: String)
    func logEntries(since: UInt64, limit: Int) -> LogResponse
    /// JSONL body of `GET /export`.
    func exportLog() -> [UInt8]
    func survey() -> SurveyResponse
    /// `reply` may be called from any queue, once.
    func runSelftest(reply: @escaping @Sendable (ControlResponse) -> Void)
    /// The same with what the request asked for. A provider that does not look at it can leave the default.
    func runSelftest(request: SelftestRequest, reply: @escaping @Sendable (ControlResponse) -> Void)
}

extension ControlProvider {
    public func runSelftest(request: SelftestRequest, reply: @escaping @Sendable (ControlResponse) -> Void) {
        runSelftest(reply: reply)
    }
}

/// A provider for tests, `greedctl` and a bare engine: Lab mode is a flag, logging goes to an optional `LogStore`,
/// and there is no selftest.
public final class StandaloneControlProvider: ControlProvider {
    private let lab = Mutex(false)
    private let fields: PhoneStatusFields
    private let log: LogStore?
    private let applied = Mutex<[LabConfig]>([])

    public init(labMode: Bool = false, fields: PhoneStatusFields = PhoneStatusFields(), log: LogStore? = nil) {
        lab.withLock { $0 = labMode }
        self.fields = fields
        self.log = log
    }

    public var labMode: Bool { lab.withLock { $0 } }
    public func setLabMode(_ on: Bool) { lab.withLock { $0 = on } }
    /// Every config the router applied, oldest first.
    public var appliedLabConfigs: [LabConfig] { applied.withLock { $0 } }

    public func phoneStatus() -> PhoneStatusFields { fields }
    public func labConfigApplied(_ lab: LabConfig) { applied.withLock { $0.append(lab) } }
    public func recordMark(_ label: String) { log?.info("mark", label) }

    public func logEntries(since: UInt64, limit: Int) -> LogResponse {
        let entries = log?.recent(afterSequence: since, limit: limit) ?? []
        return LogResponse(entries: entries, lastSequence: entries.last?.seq ?? since)
    }

    public func exportLog() -> [UInt8] { Array(log?.exportJSONL() ?? Data()) }
    public func survey() -> SurveyResponse { InterfaceInventory.survey() }

    public func runSelftest(reply: @escaping @Sendable (ControlResponse) -> Void) {
        let body = (try? GreedJSON.encode(ErrorResponse(error: "selftest unavailable"))) ?? []
        reply(ControlResponse(status: 501, body: body))
    }
}
