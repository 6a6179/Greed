import Dispatch
import Foundation
import GreedProtocol
import GreedProxy
import Synchronization

/// Phone-side status a test can flip while the fake phone runs.
public final class FakePhoneProvider: ControlProvider {
    private struct Fields {
        var status = PhoneStatusFields(appVersion: "0.0-test", gitSHA: "fake", isSimulator: true, appState: .active, bundleID: "fake.phone")
        var labMode = true
        var selftest: [UInt8] = Array(#"{"fake":true}"#.utf8)
    }

    private let fields = Mutex(Fields())
    private let marks = Mutex<[String]>([])
    private let selftests = Mutex<[SelftestRequest]>([])

    public init(labMode: Bool = true, hotspotActive: Bool = false) {
        fields.withLock {
            $0.labMode = labMode
            $0.status.hotspotActive = hotspotActive
        }
    }

    public var labMode: Bool { fields.withLock { $0.labMode } }
    public var recordedMarks: [String] { marks.withLock { $0 } }
    /// What each self-test request asked for, oldest first.
    public var recordedSelftestRequests: [SelftestRequest] { selftests.withLock { $0 } }
    public func setHotspotActive(_ on: Bool) { fields.withLock { $0.status.hotspotActive = on } }
    public func setLabMode(_ on: Bool) { fields.withLock { $0.labMode = on } }
    public func setSelftestBody(_ body: [UInt8]) { fields.withLock { $0.selftest = body } }

    public func phoneStatus() -> PhoneStatusFields { fields.withLock { $0.status } }
    public func labConfigApplied(_ lab: LabConfig) {}
    public func recordMark(_ label: String) { marks.withLock { $0.append(label) } }
    public func logEntries(since: UInt64, limit: Int) -> LogResponse { LogResponse(entries: [], lastSequence: since) }
    public func exportLog() -> [UInt8] { Array("{\"fake\":true}\n".utf8) }
    public func survey() -> SurveyResponse { SurveyResponse(interfaces: [], hotspotActive: phoneStatus().hotspotActive) }

    public func runSelftest(reply: @escaping @Sendable (ControlResponse) -> Void) {
        reply(ControlResponse(body: fields.withLock { $0.selftest }))
    }

    public func runSelftest(request: SelftestRequest, reply: @escaping @Sendable (ControlResponse) -> Void) {
        selftests.withLock { $0.append(request) }
        runSelftest(reply: reply)
    }
}

/// A cellular source that reports one fixed answer, so a test chooses what the phone claims about its cellular path.
public struct FakeCellularSource: CellularPathSource {
    public var snapshot: CellularPathSnapshot

    public init(status: CellularPathStatus) {
        snapshot = CellularPathSnapshot(
            status: CellularStatus(status: status, unsatisfiedReason: status == .unsatisfied ? "cellularDenied" : nil, supportsIPv4: true, supportsIPv6: true)
        )
    }

    public func start(queue: DispatchSerialQueue, handler: @escaping @Sendable (CellularPathSnapshot) -> Void) {
        let snap = snapshot
        queue.async { handler(snap) }
    }

    public func cancel() {}
}

/// The real `ProxyEngine` on loopback with the system default route as egress, standing in for the phone app. The
/// target guard is off by default so local origins are reachable, which is also why it can never be mistaken for a
/// device configuration.
public final class FakePhone: Sendable {
    public struct Options: Sendable {
        public var port: UInt16 = 0
        public var labMode = true
        public var guardEnabled = false
        public var hotspotActive = false
        /// When set, the phone claims this cellular status and `egressPolicy` becomes `cellularRequired`.
        public var cellular: CellularPathStatus?

        public init() {}
    }

    public let engine: ProxyEngine
    public let provider: FakePhoneProvider
    public let port: UInt16
    public let instanceID: String

    init(engine: ProxyEngine, provider: FakePhoneProvider, port: UInt16, instanceID: String) {
        self.engine = engine
        self.provider = provider
        self.port = port
        self.instanceID = instanceID
    }

    public static func start(_ options: Options = Options()) async throws -> FakePhone {
        let provider = FakePhoneProvider(labMode: options.labMode, hotspotActive: options.hotspotActive)
        var lab = LabConfig.simulatorDefault
        let cellular: any CellularPathSource
        if let status = options.cellular {
            lab.egressPolicy = .cellularRequired
            cellular = FakeCellularSource(status: status)
        } else {
            cellular = FakeCellularSource(status: .unknown)
        }
        let security = SecurityConfig(bindStrategy: .loopbackOnly, lanAccess: .off, targetGuardEnabled: options.guardEnabled)
        let instanceID = "fake-" + String(UInt32.random(in: 0...UInt32.max), radix: 16)
        var limits = ProxyLimits()
        limits.tickInterval = 0.25
        let engine = ProxyEngine(cellular: cellular, provider: provider)
        try await engine.start(ProxyConfiguration(port: options.port, lab: lab, security: security, instanceID: instanceID, token: AuthToken.generate(), limits: limits))
        for _ in 0..<500 {
            let snap = await engine.snapshot()
            if snap.listener.state == .ready, let port = snap.listener.port {
                return FakePhone(engine: engine, provider: provider, port: port, instanceID: instanceID)
            }
            if snap.listener.state == .failed { throw FakePhoneError.listenerFailed(snap.listener.lastError ?? "unknown") }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw FakePhoneError.listenerFailed("listener did not become ready")
    }

    public func stop() async { await engine.stop() }
}

public enum FakePhoneError: Error, Sendable, Equatable {
    case listenerFailed(String)
}
