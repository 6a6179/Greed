import CryptoKit
import Dispatch
import Foundation
import GreedProtocol
import GreedProxy
import GreedSupport
import GreedTestSupport
import Network
import Synchronization
import Testing

/// Everything in this target runs serially: the engine tests share one process-wide file descriptor limit and
/// several of them are timing sensitive, so overlapping the heavy ones would only add noise.
@Suite(.serialized) enum ProxyTests {}

/// A cellular source that never reports anything, so tests do not depend on the machine's network state.
struct SilentCellularSource: CellularPathSource {
    func start(queue: DispatchSerialQueue, handler: @escaping @Sendable (CellularPathSnapshot) -> Void) {}
    func cancel() {}
}

struct FixedCellularSource: CellularPathSource {
    var snapshot: CellularPathSnapshot
    func start(queue: DispatchSerialQueue, handler: @escaping @Sendable (CellularPathSnapshot) -> Void) {
        queue.async { handler(snapshot) }
    }
    func cancel() {}
}

struct FixedNAT64Source: NAT64PrefixSource {
    var answers: [GreedProtocol.IPv6Address]
    func lookup(interfaceIndex: UInt32, queue: DispatchSerialQueue, completion: @escaping @Sendable ([GreedProtocol.IPv6Address]) -> Void) {
        let a = answers
        queue.async { completion(a) }
    }
}

/// A dialer that never touches the network.
struct ScriptedDialer: Dialer {
    var outcome: @Sendable (DialRequest) -> DialOutcome?

    struct Handle: DialHandle { func cancel() {} }

    func dial(_ request: DialRequest, queue: DispatchSerialQueue, completion: @escaping @Sendable (DialOutcome) -> Void) -> any DialHandle {
        if let result = outcome(request) { queue.async { completion(result) } }
        return Handle()
    }
}

/// Records every request, then delegates.
final class RecordingDialer: Dialer {
    let inner: any Dialer
    let requests = Mutex<[DialRequest]>([])

    init(_ inner: any Dialer = NetworkDialer()) { self.inner = inner }

    func dial(_ request: DialRequest, queue: DispatchSerialQueue, completion: @escaping @Sendable (DialOutcome) -> Void) -> any DialHandle {
        requests.withLock { $0.append(request) }
        return inner.dial(request, queue: queue, completion: completion)
    }
}

extension ProxyLimits {
    /// Short tick so deadlines are observable in tests; every other bound keeps its production value.
    static var fast: ProxyLimits {
        var l = ProxyLimits()
        l.tickInterval = 0.05
        return l
    }
}

struct Harness {
    let engine: ProxyEngine
    let port: UInt16
    let provider: StandaloneControlProvider

    func snapshot() async -> EngineSnapshot { await engine.snapshot() }
    func stop() async { await engine.stop() }

    /// Waits until `condition` holds on a fresh snapshot.
    func eventually(timeout: Double = 10, _ condition: (EngineSnapshot) -> Bool) async -> EngineSnapshot {
        let deadline = Date().addingTimeInterval(timeout)
        var snap = await snapshot()
        while !condition(snap), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
            snap = await snapshot()
        }
        return snap
    }
}

func makeHarness(
    lab: LabConfig = .simulatorDefault,
    security: SecurityConfig = .simulatorDefault,
    limits: ProxyLimits = .fast,
    exempt: Set<UInt16> = [],
    dialer: any Dialer = NetworkDialer(),
    peer: (@Sendable (GreedProtocol.IPAddress?) -> GreedProtocol.IPAddress?)? = nil,
    token: AuthToken? = nil,
    instanceID: String = "test-instance",
    cellular: any CellularPathSource = SilentCellularSource(),
    nat64: any NAT64PrefixSource = FixedNAT64Source(answers: []),
    synthesizer: any AddressSynthesizer = FailingSynthesizer(),
    labMode: Bool = false,
    heartbeatClock: any HeartbeatClock = SystemHeartbeatClock(),
    beforeStart: (@Sendable () -> Void)? = nil
) async throws -> Harness {
    FileDescriptorLimit.raise(toward: 20_000)
    let provider = StandaloneControlProvider(labMode: labMode)
    let engine = ProxyEngine(
        dialer: dialer, cellular: cellular, nat64Source: nat64, synthesizer: synthesizer, provider: provider, log: nil,
        heartbeatClock: heartbeatClock, testing: EngineTesting(peerAddress: peer, guardExemptPorts: exempt)
    )
    beforeStart?()
    try await engine.start(ProxyConfiguration(port: 0, lab: lab, security: security, instanceID: instanceID, token: token, limits: limits))
    var port: UInt16?
    for _ in 0..<500 {
        let snap = await engine.snapshot()
        if snap.listener.state == .ready, let p = snap.listener.port {
            port = p
            break
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    guard let port else { throw TestFailure("listener did not become ready") }
    return Harness(engine: engine, port: port, provider: provider)
}

struct FailingSynthesizer: AddressSynthesizer {
    func synthesize(_ address: GreedProtocol.IPv4Address, queue: DispatchSerialQueue, completion: @escaping @Sendable ([GreedProtocol.IPv6Address]) -> Void) {
        queue.async { completion([]) }
    }
}

struct TestFailure: Error, CustomStringConvertible {
    var description: String
    init(_ d: String) { description = d }
}

// MARK: Raw client

enum Chunk: Equatable {
    case data(Data)
    /// Orderly end (FIN).
    case eof
    case reset(String)
    case timeout
}

/// A scripted TCP client over `NWConnection`, so tests can write exact bytes in exact chunks and observe FIN versus reset.
final class RawClient: Sendable {
    let connection: NWConnection
    let queue = DispatchQueue(label: "app.greed.test-client")
    /// Network.framework can deliver the last bytes and the FIN in one callback; the FIN must not be lost.
    private let finSeen = Mutex(false)

    init(port: UInt16, host: String = "127.0.0.1") {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params)
    }

    static func connect(port: UInt16) async throws -> RawClient {
        // A connect is now and then refused with "address in use": about one full run in five has some, here and on a
        // hosted runner, early in the run and in small tests. It goes with the listener, not the moment: five more
        // connects in the next few milliseconds are all refused, while the tests before and after, each with a
        // listener of its own, are not. Why the system does it is not established (see `RefusedConnect`), so this
        // waits it out for up to three seconds and prints what it saw.
        let started = ContinuousClock.now
        var attempt = 0
        while true {
            let c = RawClient(port: port)
            do {
                try await c.start()
                if attempt > 0 {
                    let waited = (ContinuousClock.now - started).formatted(.units(allowed: [.milliseconds], width: .narrow))
                    FileHandle.standardError.write(Data("note: the connect to 127.0.0.1:\(port) worked on attempt \(attempt + 1), \(waited) after the first try\n".utf8))
                }
                return c
            } catch NWError.posix(.EADDRINUSE) where ContinuousClock.now - started < .seconds(3) {
                attempt += 1
                FileHandle.standardError.write(Data("note: a test client's connect met \"address in use\" and was retried\n".utf8))
                RefusedConnect.report(port: port, state: "\(c.connection.state)", attempt: attempt)
                c.connection.cancel()
                try await Task.sleep(for: .milliseconds(min(10 * attempt, 100)))
            }
        }
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let once = ProbeOnce()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.take() { continuation.resume() }
                case .failed(let e): if once.take() { continuation.resume(throwing: e) }
                case .waiting(let e): if once.take() { continuation.resume(throwing: e) }
                case .cancelled: if once.take() { continuation.resume(throwing: TestFailure("cancelled")) }
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    func send(_ bytes: some Sequence<UInt8>) async throws {
        let data = Data(bytes)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func send(_ text: String) async throws { try await send(Array(text.utf8)) }

    func sendFIN() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in continuation.resume() })
        }
    }

    func receive(max: Int = 64 * 1024, timeout: Double = 10) async -> Chunk {
        if finSeen.withLock({ $0 }) { return .eof }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Chunk, Never>) in
            let once = ProbeOnce()
            connection.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, isComplete, error in
                guard once.take() else { return }
                if let error { continuation.resume(returning: .reset("\(error)")) }
                else if let data, !data.isEmpty {
                    if isComplete { self.finSeen.withLock { $0 = true } }
                    continuation.resume(returning: .data(data))
                }
                else if isComplete { continuation.resume(returning: .eof) }
                else { continuation.resume(returning: .data(Data())) }
            }
            queue.asyncAfter(deadline: .now() + timeout) {
                if once.take() { continuation.resume(returning: .timeout) }
            }
        }
    }

    /// Exactly `n` bytes, or whatever ended the stream first.
    func receive(exactly n: Int, timeout: Double = 10) async -> (Data, Chunk?) {
        var out = Data()
        while out.count < n {
            switch await receive(max: n - out.count, timeout: timeout) {
            case .data(let d): out.append(d)
            case let other: return (out, other)
            }
        }
        return (out, nil)
    }

    /// Reads until the stream ends. `end` says how.
    func readAll(limit: Int = 64 << 20, timeout: Double = 15) async -> (data: Data, end: Chunk) {
        var out = Data()
        while out.count < limit {
            switch await receive(timeout: timeout) {
            case .data(let d): out.append(d)
            case let other: return (out, other)
            }
        }
        return (out, .timeout)
    }

    func close() { connection.forceCancel() }
}

final class ProbeOnce: Sendable {
    private let flag = Mutex(false)
    func take() -> Bool { flag.withLock { let was = $0; $0 = true; return !was } }
}

// MARK: Protocol helpers

enum SocksTarget {
    case domain(String)
    case ipv4([UInt8])
    case ipv6([UInt8])
}

func socks5Request(_ target: SocksTarget, port: UInt16, command: UInt8 = 1) -> [UInt8] {
    var out: [UInt8] = [5, command, 0]
    switch target {
    case .domain(let name): out += [3, UInt8(name.utf8.count)] + Array(name.utf8)
    case .ipv4(let a): out += [1] + a
    case .ipv6(let a): out += [4] + a
    }
    return out + [UInt8(port >> 8), UInt8(port & 0xff)]
}

/// Opens a SOCKS5 tunnel and returns the client positioned after the success reply.
func socks5Tunnel(proxy: UInt16, _ target: SocksTarget, port: UInt16) async throws -> RawClient {
    let c = try await RawClient.connect(port: proxy)
    try await c.send([5, 1, 0])
    let (greeting, _) = await c.receive(exactly: 2)
    guard Array(greeting) == [5, 0] else { throw TestFailure("greeting \(Array(greeting))") }
    try await c.send(socks5Request(target, port: port))
    let (reply, _) = await c.receive(exactly: 10)
    guard Array(reply.prefix(2)) == [5, 0] else { throw TestFailure("reply \(Array(reply))") }
    return c
}

func httpStatus(_ data: Data) -> Int? {
    let line = String(decoding: data.prefix(while: { $0 != 13 }), as: UTF8.self)
    let parts = line.split(separator: " ")
    return parts.count >= 2 ? Int(parts[1]) : nil
}

func httpBody(_ data: Data) -> Data {
    guard let r = data.range(of: Data("\r\n\r\n".utf8)) else { return Data() }
    return Data(data[r.upperBound...])
}

func controlRequest(_ method: String, _ path: String, extraHeaders: [String] = [], host: String = "127.0.0.1", body: String? = nil, control: Bool = true) -> String {
    var lines = ["\(method) \(path) HTTP/1.1", "Host: \(host)"]
    if control { lines.append("\(Wire.controlHeaderName): \(Wire.controlHeaderValue)") }
    lines += extraHeaders
    if let body { lines.append("Content-Length: \(body.utf8.count)") }
    return lines.joined(separator: "\r\n") + "\r\n\r\n" + (body ?? "")
}

/// One-shot request to the proxy port; returns the whole response.
func roundTrip(port: UInt16, _ request: String, timeout: Double = 10) async throws -> Data {
    let c = try await RawClient.connect(port: port)
    defer { c.close() }
    try await c.send(request)
    return await c.readAll(limit: 4 << 20, timeout: timeout).data
}

// MARK: curl

struct CurlResult {
    var status: Int32
    var stdout: Data
    var stderr: String
}

func runCurl(_ arguments: [String], timeout: Double = 30) async throws -> CurlResult {
    try await withCheckedThrowingContinuation { continuation in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        // The environment's proxy variables must not leak into a test that configures its own proxy.
        var env = ProcessInfo.processInfo.environment
        for key in ["http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "no_proxy", "NO_PROXY"] { env[key] = nil }
        process.environment = env
        process.arguments = ["--silent", "--show-error", "--max-time", "\(Int(timeout))"] + arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let outData = Mutex(Data())
        let errData = Mutex(Data())
        out.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { outData.withLock { $0.append(d) } }
        }
        err.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { errData.withLock { $0.append(d) } }
        }
        process.terminationHandler = { p in
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            outData.withLock { $0.append(out.fileHandleForReading.readDataToEndOfFile()) }
            let result = CurlResult(
                status: p.terminationStatus, stdout: outData.withLock { $0 },
                stderr: String(decoding: errData.withLock { $0 }, as: UTF8.self)
            )
            continuation.resume(returning: result)
        }
        do { try process.run() } catch { continuation.resume(throwing: error) }
    }
}

/// Resident memory footprint of this process, for the bounded-memory assertion.
func physicalFootprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}

extension SHA256.Digest {
    init(sha256Of data: Data) { self = SHA256.hash(data: data) }
}
