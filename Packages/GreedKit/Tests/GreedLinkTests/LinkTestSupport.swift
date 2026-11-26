import CryptoKit
import Dispatch
import Foundation
import GreedProtocol
import GreedTestSupport
import Network
import Synchronization
import Testing

@testable import GreedLink

/// Everything in this target runs serially: the tests share process-wide resources (descriptors, ports) and several are
/// timing sensitive.
@Suite(.serialized) enum LinkTests {}

struct TestFailure: Error, CustomStringConvertible {
    var description: String
    init(_ d: String) { description = d }
}

/// Not a real UDID; the shape is irrelevant to the fake.
let fakeUDID = "00000000-FAKEDEVICE000A"
let otherUDID = "00000000-FAKEDEVICE000B"

/// Polls until `condition` holds or `timeout` passes.
func waitUntil(timeout: Double = 10, interval: Double = 0.02, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .seconds(interval))
    }
    return await condition()
}

/// A fake phone behind a fake usbmuxd, with the phone's proxy port mapped through.
struct Rig {
    let phone: FakePhone
    let mux: FakeUsbmuxd
    let client: UsbmuxClient

    static func make(
        devices: [FakeUsbmuxd.Device] = [FakeUsbmuxd.Device(deviceID: 1, udid: fakeUDID)],
        phone options: FakePhone.Options = FakePhone.Options()
    ) async throws -> Rig {
        let phone = try await FakePhone.start(options)
        let mux = FakeUsbmuxd(devices: devices, portMap: [Wire.phoneProxyPort: phone.port])
        try mux.start()
        return Rig(phone: phone, mux: mux, client: UsbmuxClient(socketPath: mux.socketPath))
    }

    func stop() async {
        mux.stop()
        await phone.stop()
    }

    func dialer(deviceID: Int = 1) -> PhoneDialer { .usbmux(client: client, deviceID: deviceID, port: Wire.phoneProxyPort) }

    func supervisorConfiguration(preferredUDID: String? = nil) -> LinkConfiguration {
        LinkConfiguration(
            usbmux: client, forwarderPort: 0, preferredUDID: preferredUDID, healthyInterval: 0.2,
            unhealthyBackoff: [0.05, 0.1], idleInterval: 0.3, silenceDeadline: 0.6, probeDeadline: 3
        )
    }
}

/// A `Mutex` that can be captured by closures.
final class Locked<Value: Sendable>: Sendable {
    private let mutex: Mutex<Value>
    init(_ value: Value) { mutex = Mutex(value) }
    func withLock<R: Sendable>(_ body: (inout Value) -> R) -> R { mutex.withLock { body(&$0) } }
}

/// Collects a usbmux event stream in the background.
final class EventLog: Sendable {
    private let events = Locked<[UsbmuxEvent]>([])
    private let task: Task<Void, Never>

    init(_ stream: AsyncStream<UsbmuxEvent>) {
        let box = events
        task = Task {
            for await event in stream { box.withLock { $0.append(event) } }
        }
    }

    var all: [UsbmuxEvent] { events.withLock { $0 } }
    func stop() { task.cancel() }

    func count(where predicate: (UsbmuxEvent) -> Bool) -> Int { all.filter(predicate).count }

    func waitFor(timeout: Double = 10, _ predicate: @Sendable (UsbmuxEvent) -> Bool, after index: Int = 0) async -> Bool {
        await waitUntil(timeout: timeout) { all.dropFirst(index).contains(where: predicate) }
    }
}

// MARK: curl

struct CurlResult {
    var exitCode: Int32
    var seconds: Double
}

/// Runs the system curl against a SOCKS5 proxy and writes the body to `output`.
func curlThroughSocks(
    proxyPort: UInt16, url: String, output: String = "/dev/null", extra: [String] = [], maxTime: Int = 60
) async throws -> CurlResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    process.arguments = [
        "-sS", "--noproxy", "", "--socks5-hostname", "127.0.0.1:\(proxyPort)", "--max-time", "\(maxTime)", "-o", output,
    ] + extra + [url]
    process.standardError = FileHandle.nullDevice
    let start = Date()
    return try await withCheckedThrowingContinuation { continuation in
        process.terminationHandler = { p in
            continuation.resume(returning: CurlResult(exitCode: p.terminationStatus, seconds: Date().timeIntervalSince(start)))
        }
        do { try process.run() } catch { continuation.resume(throwing: error) }
    }
}

func sha256Hex(ofFile path: String) throws -> String {
    let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
    return ByteGenerator.hex(hasher.finalize())
}

func temporaryPath(_ name: String) -> String {
    NSTemporaryDirectory() + "greed-link-test-\(UInt32.random(in: 0...UInt32.max))-\(name)"
}

// MARK: Stub phone

/// A loopback TCP server that answers the first request with fixed bytes, for phones that cannot be built from the real engine
/// (a different API version).
final class StubServer: Sendable {
    let port: UInt16
    private let listener: NWListener

    init(response: [UInt8]) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "app.greed.stub-server")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                connection.send(content: Data(response), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    connection.cancel()
                })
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

    func stop() { listener.cancel() }

    static func http(json: String, status: Int = 200) -> [UInt8] {
        Array("HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n\(json)".utf8)
    }
}
