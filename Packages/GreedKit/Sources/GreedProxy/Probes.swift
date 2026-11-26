import Dispatch
import Foundation
import GreedProtocol
import Network
import Synchronization

/// Where a probe fetches from. Defaults point at public services; tests aim them at a loopback origin.
public struct ProbeEndpoint: Sendable, Equatable {
    public var host: String
    public var port: UInt16
    public var path: String
    public var tls: Bool

    public init(host: String, port: UInt16, path: String, tls: Bool) {
        self.host = host
        self.port = port
        self.path = path
        self.tls = tls
    }

    public static let publicIP = ProbeEndpoint(host: "api.ipify.org", port: 443, path: "/", tls: true)
    public static func download(bytes: Int = 25_000_000) -> ProbeEndpoint {
        ProbeEndpoint(host: "speed.cloudflare.com", port: 443, path: "/__down?bytes=\(bytes)", tls: true)
    }
}

public struct PublicIPResult: Codable, Sendable, Equatable {
    public var ok: Bool
    public var address: String?
    public var interfaceName: String?
    public var interfaceType: String?
    public var milliseconds: Double
    public var error: String?
}

public struct SpeedResult: Codable, Sendable, Equatable {
    public var ok: Bool
    public var bytes: Int
    public var seconds: Double
    public var bytesPerSecond: Double
    public var timeToFirstByteMilliseconds: Double
    public var interfaceName: String?
    public var error: String?
    /// Set when the time limit ended a transfer that was still running. The rate is real, but it is not a full download.
    /// Absent from a phone build that predates it.
    public var truncated: Bool?

    public init(
        ok: Bool, bytes: Int, seconds: Double, bytesPerSecond: Double, timeToFirstByteMilliseconds: Double,
        interfaceName: String? = nil, error: String? = nil, truncated: Bool? = nil
    ) {
        self.ok = ok
        self.bytes = bytes
        self.seconds = seconds
        self.bytesPerSecond = bytesPerSecond
        self.timeToFirstByteMilliseconds = timeToFirstByteMilliseconds
        self.interfaceName = interfaceName
        self.error = error
        self.truncated = truncated
    }
}

public struct NAT64Result: Codable, Sendable, Equatable {
    public var ok: Bool
    public var prefix: String?
    public var answers: [String]
    public var interfaceIndex: UInt32?
    /// What `1.1.1.1` would become under the discovered prefix: the literal handling the proxy would apply.
    public var sampleSynthesis: String?
    public var error: String?
}

/// Diagnostics usable from the phone and from `greedctl`. Each probe connects with the same outbound parameters the
/// proxy uses for the given egress policy, so a result describes the path relayed traffic would take.
public enum DiagnosticsProbes {
    public static func publicIP(
        egress: EgressPolicy, cellularInterface: NWInterface? = nil,
        endpoint: ProbeEndpoint = .publicIP, timeout: Double = 10
    ) async -> PublicIPResult {
        let r = await HTTPFetch.run(
            endpoint: endpoint, egress: egress, cellularInterface: cellularInterface,
            timeout: timeout, byteLimit: 4096, captureLimit: 4096
        )
        let text = String(decoding: r.body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let address = IPAddress(string: text)
        var error = r.error
        if error == nil, r.status != 200 { error = "HTTP \(r.status ?? 0)" }
        if error == nil, address == nil { error = "unrecognised answer" }
        return PublicIPResult(
            ok: error == nil, address: address?.description, interfaceName: r.interfaceName, interfaceType: r.interfaceType,
            milliseconds: r.totalSeconds * 1000, error: error
        )
    }

    /// Downloads until the body ends, `byteLimit` bytes have arrived or `timeout` passes. Running out of time after the
    /// body started is a good, `truncated` sample; only a failure to get a body at all is an error.
    public static func downloadSpeed(
        egress: EgressPolicy, cellularInterface: NWInterface? = nil,
        endpoint: ProbeEndpoint = .download(), timeout: Double = 30, byteLimit: Int = Int.max
    ) async -> SpeedResult {
        let r = await HTTPFetch.run(
            endpoint: endpoint, egress: egress, cellularInterface: cellularInterface,
            timeout: timeout, byteLimit: byteLimit, captureLimit: 0
        )
        var error = r.error
        var truncated = false
        if error == "timeout", r.status == 200, r.bodyBytes > 0 {
            error = nil
            truncated = true
        }
        if error == nil, r.status != 200 { error = "HTTP \(r.status ?? 0)" }
        if error == nil, r.bodyBytes == 0 { error = "no data" }
        let seconds = max(r.bodySeconds, 0.001)
        return SpeedResult(
            ok: error == nil, bytes: r.bodyBytes, seconds: r.bodySeconds, bytesPerSecond: Double(r.bodyBytes) / seconds,
            timeToFirstByteMilliseconds: r.firstByteSeconds * 1000, interfaceName: r.interfaceName, error: error,
            truncated: truncated ? true : nil
        )
    }

    /// Asks the system for the AAAA answers of `ipv4only.arpa` on the cellular interface and infers the prefix.
    public static func nat64(
        interfaceIndex: UInt32?, source: any NAT64PrefixSource = DNSServiceNAT64Source()
    ) async -> NAT64Result {
        guard let interfaceIndex else {
            return NAT64Result(ok: false, prefix: nil, answers: [], interfaceIndex: nil, sampleSynthesis: nil, error: "no cellular interface")
        }
        let queue = DispatchSerialQueue(label: "app.greed.nat64-probe")
        let answers: [GreedProtocol.IPv6Address] = await withCheckedContinuation { continuation in
            queue.async {
                source.lookup(interfaceIndex: interfaceIndex, queue: queue) { continuation.resume(returning: $0) }
            }
        }
        let prefix = NAT64Discovery.infer(fromAAAA: answers)
        return NAT64Result(
            ok: prefix != nil, prefix: prefix.map { "\($0.prefix)/\($0.length)" }, answers: answers.map(\.description),
            interfaceIndex: interfaceIndex,
            sampleSynthesis: prefix.map { $0.synthesize(GreedProtocol.IPv4Address(1, 1, 1, 1)).description },
            error: answers.isEmpty ? "no AAAA answers (the network may not use NAT64)" : (prefix == nil ? "answers did not match a NAT64 prefix" : nil)
        )
    }
}

struct FetchResult: Sendable {
    var status: Int?
    var body: [UInt8] = []
    var bodyBytes = 0
    var totalSeconds = 0.0
    var firstByteSeconds = 0.0
    var bodySeconds = 0.0
    var interfaceName: String?
    var interfaceType: String?
    var error: String?
}

/// A minimal HTTP/1.0 GET over `NWConnection`. HTTP/1.0 keeps the body un-chunked, so counting bytes after the head
/// is exact.
enum HTTPFetch {
    static func run(
        endpoint: ProbeEndpoint, egress: EgressPolicy, cellularInterface: NWInterface?,
        timeout: Double, byteLimit: Int, captureLimit: Int
    ) async -> FetchResult {
        await withCheckedContinuation { continuation in
            let op = FetchOperation(
                endpoint: endpoint, egress: egress, cellularInterface: cellularInterface,
                timeout: timeout, byteLimit: byteLimit, captureLimit: captureLimit, continuation: continuation
            )
            op.start()
        }
    }
}

private final class FetchOperation: Sendable {
    private struct State {
        var done = false
        var head: [UInt8] = []
        var headEnd: Int?
        var result = FetchResult()
        var firstByteAt: DispatchTime?
        var bodyStartedAt: DispatchTime?
    }

    private let endpoint: ProbeEndpoint
    private let egress: EgressPolicy
    private let cellularInterface: NWInterface?
    private let timeout: Double
    private let byteLimit: Int
    private let captureLimit: Int
    private let continuation: CheckedContinuation<FetchResult, Never>
    private let queue = DispatchQueue(label: "app.greed.probe")
    private let startedAt = DispatchTime.now()
    private let state = Mutex(State())
    private let connectionBox = Mutex<NWConnection?>(nil)

    init(
        endpoint: ProbeEndpoint, egress: EgressPolicy, cellularInterface: NWInterface?, timeout: Double,
        byteLimit: Int, captureLimit: Int, continuation: CheckedContinuation<FetchResult, Never>
    ) {
        self.endpoint = endpoint
        self.egress = egress
        self.cellularInterface = cellularInterface
        self.timeout = timeout
        self.byteLimit = byteLimit
        self.captureLimit = captureLimit
        self.continuation = continuation
    }

    func start() {
        let params: NWParameters
        do {
            params = try OutboundParameters.make(egress: egress, cellularInterface: cellularInterface, connectTimeout: timeout, tls: endpoint.tls)
        } catch {
            finish(error: "no cellular interface")
            return
        }
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else {
            finish(error: "bad port")
            return
        }
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: params)
        connectionBox.withLock { $0 = connection }
        connection.stateUpdateHandler = { [self] newState in
            switch newState {
            case .ready:
                let iface = connection.currentPath?.availableInterfaces.first
                state.withLock {
                    $0.result.interfaceName = iface?.name
                    $0.result.interfaceType = iface.map { DialOperation.typeName($0.type) }
                }
                let request = "GET \(endpoint.path) HTTP/1.0\r\nHost: \(endpoint.host)\r\nUser-Agent: greed-probe\r\nAccept: */*\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(request.utf8), completion: .contentProcessed { [self] error in
                    if let error { finish(error: "send: \(error)") }
                })
                receive(connection)
            case .waiting(let error):
                finish(error: "waiting: \(error)")
            case .failed(let error):
                finish(error: "failed: \(error)")
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeout) { [self] in finish(error: "timeout") }
    }

    private func receive(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, isComplete, error in
            if let data, !data.isEmpty { consume(data) }
            if let error {
                finish(error: "receive: \(error)")
                return
            }
            if isComplete || reachedLimit() {
                finish(error: nil)
            } else {
                receive(connection)
            }
        }
    }

    private func reachedLimit() -> Bool {
        state.withLock { $0.result.bodyBytes >= byteLimit }
    }

    private func consume(_ data: Data) {
        let now = DispatchTime.now()
        state.withLock { s in
            if s.firstByteAt == nil { s.firstByteAt = now }
            var bytes = data[...]
            if s.headEnd == nil {
                s.head.append(contentsOf: bytes)
                if let end = Self.headEnd(in: s.head) {
                    s.headEnd = end
                    s.result.status = Self.status(of: s.head)
                    s.bodyStartedAt = now
                    bytes = Data(s.head[end...])[...]
                    s.head = []
                } else {
                    if s.head.count > 16 * 1024 { s.headEnd = s.head.count }
                    return
                }
            }
            s.result.bodyBytes += bytes.count
            let room = captureLimit - s.result.body.count
            if room > 0 { s.result.body.append(contentsOf: bytes.prefix(room)) }
        }
    }

    private static func headEnd(in bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        for i in 0...(bytes.count - 4) where bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 && bytes[i + 3] == 10 {
            return i + 4
        }
        return nil
    }

    private static func status(of head: [UInt8]) -> Int? {
        let line = String(decoding: head.prefix(while: { $0 != 13 }), as: UTF8.self)
        let parts = line.split(separator: " ")
        return parts.count >= 2 ? Int(parts[1]) : nil
    }

    private func finish(error: String?) {
        let now = DispatchTime.now()
        let result: FetchResult? = state.withLock { s in
            guard !s.done else { return nil }
            s.done = true
            var r = s.result
            r.error = error
            r.totalSeconds = Double(now.uptimeNanoseconds &- startedAt.uptimeNanoseconds) / 1e9
            if let first = s.firstByteAt { r.firstByteSeconds = Double(first.uptimeNanoseconds &- startedAt.uptimeNanoseconds) / 1e9 }
            if let bodyStart = s.bodyStartedAt { r.bodySeconds = Double(now.uptimeNanoseconds &- bodyStart.uptimeNanoseconds) / 1e9 }
            return r
        }
        guard let result else { return }
        connectionBox.withLock {
            $0?.stateUpdateHandler = nil
            $0?.cancel()
        }
        continuation.resume(returning: result)
    }
}
