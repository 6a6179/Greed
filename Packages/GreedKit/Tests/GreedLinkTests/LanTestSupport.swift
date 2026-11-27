import Dispatch
import Foundation
import GreedMacNet
import GreedProtocol
import GreedProxy
import GreedSupport
import GreedTestSupport
import Network
import Synchronization

@testable import GreedLink

/// A control provider that answers the survey with chosen interfaces and otherwise defers to the stock fake.
final class ScriptedProvider: ControlProvider {
    let inner = FakePhoneProvider()
    private let interfaces: [InterfaceSurveyEntry]

    init(interfaces: [InterfaceSurveyEntry] = []) { self.interfaces = interfaces }

    var labMode: Bool { inner.labMode }
    func phoneStatus() -> PhoneStatusFields { inner.phoneStatus() }
    func labConfigApplied(_ lab: LabConfig) { inner.labConfigApplied(lab) }
    func recordMark(_ label: String) { inner.recordMark(label) }
    func logEntries(since: UInt64, limit: Int) -> LogResponse { inner.logEntries(since: since, limit: limit) }
    func exportLog() -> [UInt8] { inner.exportLog() }
    func survey() -> SurveyResponse { SurveyResponse(interfaces: interfaces, hotspotActive: inner.phoneStatus().hotspotActive) }
    func runSelftest(reply: @escaping @Sendable (ControlResponse) -> Void) { inner.runSelftest(reply: reply) }
}

/// The real `ProxyEngine` with LAN access on. A client that connects over `::1` is rewritten to look like a LAN peer, and
/// one over `127.0.0.1` stays loopback, so the same listener is both the USB side (pairing) and the LAN side (challenge).
struct LanPhone {
    let engine: ProxyEngine
    let port: UInt16
    let instanceID: String
    let token: AuthToken
    let provider: ScriptedProvider

    static func start(
        lanAccess: LanAccess = .authenticated, instanceID: String = "lan-test-instance", surveyInterfaces: [InterfaceSurveyEntry] = []
    ) async throws -> LanPhone {
        let provider = ScriptedProvider(interfaces: surveyInterfaces)
        let rewrite: @Sendable (GreedProtocol.IPAddress?) -> GreedProtocol.IPAddress? = { peer in
            if case .v6(let a)? = peer, a == IPv6Address.loopback { return IPAddress(string: "fd00::1") }
            return peer
        }
        let engine = ProxyEngine(
            dialer: NetworkDialer(), cellular: FakeCellularSource(status: .unknown), nat64Source: DNSServiceNAT64Source(),
            synthesizer: SystemAddressSynthesizer(), provider: provider, log: nil, heartbeatClock: SystemHeartbeatClock(),
            testing: EngineTesting(peerAddress: rewrite)
        )
        let token = AuthToken.generate()
        var limits = ProxyLimits()
        limits.tickInterval = 0.05
        let security = SecurityConfig(bindStrategy: .loopbackOnly, lanAccess: lanAccess, targetGuardEnabled: false)
        try await engine.start(ProxyConfiguration(port: 0, lab: .simulatorDefault, security: security, instanceID: instanceID, token: token, limits: limits))
        for _ in 0..<500 {
            let snap = await engine.snapshot()
            if snap.listener.state == .ready, let port = snap.listener.port {
                return LanPhone(engine: engine, port: port, instanceID: instanceID, token: token, provider: provider)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TestFailure("LAN phone listener did not become ready")
    }

    func stop() async { await engine.stop() }

    var pairing: PairRecord { PairRecord(instanceID: instanceID, token: token.base64URL, port: port, addresses: []) }

    /// The LAN side: `::1` is a LAN peer to the engine. No interface, so the socket is not bound.
    func candidate(interface: String? = nil) -> LinkCandidate {
        LinkCandidate(host: "::1", interface: interface, origin: .manual, port: port)
    }

    func fakeMux(devices: [FakeUsbmuxd.Device]) throws -> FakeUsbmuxd {
        let mux = FakeUsbmuxd(devices: devices, portMap: [Wire.phoneProxyPort: port])
        try mux.start()
        return mux
    }
}

/// A candidate source that returns a fixed list.
struct StaticSource: CandidateSource {
    var list: [LinkCandidate]
    func candidates() async -> [LinkCandidate] { list }
}

struct StaticTable: MacInterfaceTable {
    var list: [NetworkInterface]
    func interfaces() -> [NetworkInterface] { list }
}

/// Counters a test moves by hand, or that grow on every read.
final class FakeCounters: InterfaceCounterSource {
    private let state = Mutex<(values: [String: UInt64], step: [String: UInt64])>(([:], [:]))

    func set(_ name: String, _ value: UInt64) { state.withLock { $0.values[name] = value } }
    func growBy(_ name: String, perRead: UInt64) { state.withLock { $0.step[name] = perRead } }

    func counters() -> [String: UInt64] {
        state.withLock { s in
            for (name, step) in s.step { s.values[name, default: 0] += step }
            return s.values
        }
    }
}

struct NoInterfaces: InterfaceResolver {
    func resolve(name: String) async -> NWInterface? { nil }
}

func makeInterface(_ name: String, up: Bool = true, addresses: [(String, Int)], type: InterfaceFunctionalType = .wifi) -> NetworkInterface {
    NetworkInterface(
        name: name, index: 1, flags: up ? [.up, .running] : [], functionalType: type,
        addresses: addresses.map { InterfaceAddress(address: IPAddress(string: $0.0)!, prefixLength: $0.1) }
    )
}

func temporaryDirectory(_ name: String = "dir") throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("greed-link-\(UInt32.random(in: 0...UInt32.max))-\(name)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A loopback server that does something odd right after accepting, to test the client side of the handshake.
final class GreetingServer: Sendable {
    enum Behavior: Sendable { case silent, garbage, closeAtOnce }

    let port: UInt16
    private let listener: NWListener
    private let held = Locked<[NWConnection]>([])

    /// Listens on `port`, or on any free port when it is nil.
    init(_ behavior: Behavior, port wanted: UInt16? = nil) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try wanted.map { try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: $0)!) } ?? NWListener(using: parameters)
        let queue = DispatchQueue(label: "app.greed.greeting-server")
        let held = held
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            held.withLock { $0.append(connection) }
            switch behavior {
            case .silent: break
            case .garbage: connection.send(content: Data(repeating: 0x41, count: 21), completion: .contentProcessed { _ in })
            case .closeAtOnce: connection.cancel()
            }
        }
        port = try await withCheckedThrowingContinuation { continuation in
            let once = OneShot(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let e): once.resume(throwing: e)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        self.listener = listener
    }

    func stop() {
        listener.cancel()
        held.withLock { for c in $0 { c.cancel() } }
    }
}

func rawConnect(host: String, port: UInt16) async throws -> NWConnection {
    let connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    try await connection.awaitReady(queue: DispatchQueue(label: "app.greed.raw-test"))
    return connection
}

/// A SOCKS5-free sanity request: `GET /greed/v1/status` as the phone expects it.
let statusRequest = Array("GET /greed/v1/status HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Greed: 1\r\nConnection: close\r\n\r\n".utf8)

/// A loopback listener standing in front of a LAN phone, so a test can make the phone flap without stopping it.
final class LanFront: Sendable {
    enum Mode: Sendable {
        /// Pass every connection through to the real phone.
        case forward
        /// Close every connection at once: nothing answers.
        case drop
        /// The previous app build at its connection cap: the challenge is sent and answered, then the status request gets a
        /// bare 503.
        case oldPhoneAtCapacity
    }

    let port: UInt16
    private let listener: NWListener
    private let mode = Locked<Mode>(.forward)
    private let held = Locked<[NWConnection]>([])

    init(upstreamPort: UInt16, token: AuthToken, instanceID: String) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "app.greed.lan-front")
        let mode = mode
        let held = held
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            held.withLock { $0.append(connection) }
            switch mode.withLock({ $0 }) {
            case .drop: connection.cancel()
            case .forward:
                let upstream = NWConnection(host: "::1", port: NWEndpoint.Port(rawValue: upstreamPort)!, using: .tcp)
                upstream.start(queue: queue)
                held.withLock { $0.append(upstream) }
                Self.pump(connection, to: upstream)
                Self.pump(upstream, to: connection)
            case .oldPhoneAtCapacity:
                Self.refuse(connection, token: token, instanceID: instanceID)
            }
        }
        port = try await withCheckedThrowingContinuation { continuation in
            let once = OneShot(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let e): once.resume(throwing: e)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        self.listener = listener
    }

    func set(_ new: Mode) { mode.withLock { $0 = new } }

    func stop() {
        listener.cancel()
        held.withLock { for c in $0 { c.cancel() } }
    }

    private static func pump(_ from: NWConnection, to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
            if let data, !data.isEmpty { to.send(content: data, completion: .contentProcessed { _ in }) }
            if isComplete || error != nil {
                to.cancel()
            } else {
                pump(from, to: to)
            }
        }
    }

    /// Checks the answer to the challenge the way the phone does, then replies 503 to whatever follows.
    private static func refuse(_ connection: NWConnection, token: AuthToken, instanceID: String) {
        // The nonce is the phone's own, so the server value that sent the challenge is the one that must verify the answer.
        let server = Locked(LANAuthServer(token: token, instanceID: instanceID))
        let challenge = server.withLock { Data($0.challengeBytes) }
        connection.send(content: challenge, completion: .contentProcessed { _ in })
        func reply() {
            connection.send(content: Data(Replies.http(status: 503)), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
        }
        func read(authenticated: Bool) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    if authenticated {
                        reply()
                        return
                    }
                    switch server.withLock({ $0.receive(data) }) {
                    case .needMore: break
                    case .failed:
                        connection.cancel()
                        return
                    case .authenticated(let residual):
                        if !residual.isEmpty {
                            reply()
                            return
                        }
                        if !isComplete, error == nil {
                            read(authenticated: true)
                            return
                        }
                    }
                }
                if isComplete || error != nil { connection.cancel() } else { read(authenticated: authenticated) }
            }
        }
        read(authenticated: false)
    }
}
