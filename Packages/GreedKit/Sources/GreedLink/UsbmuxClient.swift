#if os(macOS)
import Dispatch
import Foundation
import GreedProtocol
import Network
import Synchronization

/// What can go wrong talking to usbmuxd, with the protocol's result codes given names.
public enum UsbmuxError: Error, Sendable, Equatable, CustomStringConvertible {
    /// usbmuxd is not running or its socket cannot be reached.
    case socketUnavailable(String)
    case timeout
    /// Result 1.
    case badCommand
    /// Result 2: no such device (it just detached, or the ID is stale).
    case badDevice
    /// Result 3: the device is there but nothing listens on that port.
    case connectionRefused
    /// Result 6.
    case badVersion
    case unexpectedResult(Int)
    case protocolViolation(String)
    /// usbmuxd closed the socket mid-conversation.
    case closed

    public var description: String {
        switch self {
        case .socketUnavailable(let why): "usbmuxd unavailable (\(why))"
        case .timeout: "usbmuxd did not answer in time"
        case .badCommand: "usbmuxd: bad command (1)"
        case .badDevice: "usbmuxd: no such device (2)"
        case .connectionRefused: "usbmuxd: connection refused by device (3)"
        case .badVersion: "usbmuxd: bad protocol version (6)"
        case .unexpectedResult(let n): "usbmuxd: unexpected result \(n)"
        case .protocolViolation(let why): "usbmuxd protocol violation (\(why))"
        case .closed: "usbmuxd closed the connection"
        }
    }

    init(result: UsbmuxResult) {
        switch result {
        case .ok: self = .protocolViolation("ok treated as error")
        case .badCommand: self = .badCommand
        case .badDevice: self = .badDevice
        case .connectionRefused: self = .connectionRefused
        case .badVersion: self = .badVersion
        case .other(let n): self = .unexpectedResult(n)
        }
    }

    init(_ error: any Error) {
        switch error {
        case let e as UsbmuxError: self = e
        case let e as StreamError:
            switch e {
            case .closed: self = .closed
            case .timeout: self = .timeout
            case .refused: self = .connectionRefused
            case .cancelled: self = .closed
            case .peerEnded: self = .socketUnavailable(e.peerEndedText ?? "connection ended")
            case .failed(let why): self = .socketUnavailable(why)
            }
        case let e as Usbmux.DecodeError: self = .protocolViolation("\(e)")
        case is CancellationError: self = .closed
        default: self = .socketUnavailable("\(error)")
        }
    }
}

public enum UsbmuxEvent: Sendable, Equatable {
    /// The Listen subscription is established. usbmuxd now replays an `attached` for every device it already knows,
    /// so a consumer should forget its device set when it sees this.
    case listening
    case attached(UsbmuxDevice)
    case detached(deviceID: Int)
    case paired(deviceID: Int)
    /// The subscription broke (usbmuxd restarted or is gone); a retry follows after a backoff.
    case lost(String)
}

/// Native usbmuxd client over its unix socket. `NWConnection` with TCP parameters works against `NWEndpoint.unix`,
/// so one stream type serves everything and `Relay` is reused unchanged for forwarding.
public struct UsbmuxClient: Sendable {
    public static let systemSocketPath = "/var/run/usbmuxd"
    public static let socketEnvironmentKey = "GREED_USBMUXD_SOCKET"

    public let socketPath: String
    public let progName: String

    public init(socketPath: String = UsbmuxClient.defaultSocketPath(), progName: String = Usbmux.defaultProgName) {
        self.socketPath = socketPath
        self.progName = progName
    }

    public static func defaultSocketPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let path = environment[socketEnvironmentKey], !path.isEmpty { return path }
        return systemSocketPath
    }

    // MARK: Requests

    /// Attached devices. Wi-Fi sync entries are dropped unless `includeNetwork` is set.
    public func listDevices(includeNetwork: Bool = false, timeout: Double = 3) async throws -> [UsbmuxDevice] {
        let queue = DispatchQueue(label: "app.greed.usbmux.list")
        let connection = try await open(queue: queue, timeout: timeout)
        defer { connection.cancel() }
        do {
            let message = try await withDeadline(timeout, onExpire: { connection.cancel() }) {
                try await self.exchange(.listDevices, tag: 1, on: connection)
            }
            guard case .deviceList(let devices) = message else {
                throw UsbmuxError.protocolViolation("expected a device list")
            }
            return includeNetwork ? devices : devices.filter(\.isUSB)
        } catch {
            throw UsbmuxError(error)
        }
    }

    /// Opens a stream to `port` on the device. On success the returned connection is a raw byte stream, already
    /// started on `queue`; the caller owns it. Exactly the reply's bytes are consumed, so nothing the device sent
    /// right after the result is lost.
    public func connect(deviceID: Int, port: UInt16, queue: DispatchQueue, timeout: Double = 5) async throws -> NWConnection {
        let connection = try await open(queue: queue, timeout: timeout)
        do {
            let message = try await withDeadline(timeout, onExpire: { connection.cancel() }) {
                try await self.exchange(.connect(deviceID: deviceID, port: port), tag: 1, on: connection)
            }
            guard case .result(let result) = message else { throw UsbmuxError.protocolViolation("expected a result") }
            guard result == .ok else { throw UsbmuxError(result: result) }
            return connection
        } catch {
            connection.cancel()
            throw UsbmuxError(error)
        }
    }

    /// A long-lived subscription. It reconnects with a backoff of 0.25, 0.5, 1, 2 then 3 s while usbmuxd is away,
    /// and yields `.listening` every time it is back.
    public func events(maxBackoff: Double = 3) -> AsyncStream<UsbmuxEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: UsbmuxEvent.self, bufferingPolicy: .unbounded)
        let task = Task {
            var delay = 0.25
            while !Task.isCancelled {
                let reason: String
                let established = Mutex(false)
                do {
                    try await self.listenOnce(continuation: continuation) { established.withLock { $0 = true } }
                    reason = "usbmuxd closed the subscription"
                } catch is CancellationError {
                    break
                } catch {
                    reason = "\(UsbmuxError(error))"
                }
                if Task.isCancelled { break }
                if established.withLock({ $0 }) { delay = 0.25 }
                continuation.yield(.lost(reason))
                try? await Task.sleep(for: .seconds(delay))
                delay = min(delay * 2, maxBackoff)
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    // MARK: Plumbing

    private func open(queue: DispatchQueue, timeout: Double) async throws -> NWConnection {
        let connection = NWConnection(to: .unix(path: socketPath), using: .tcp)
        do {
            try await withDeadline(timeout, onExpire: { connection.cancel() }) {
                try await connection.awaitReady(queue: queue)
            }
        } catch {
            connection.cancel()
            let mapped = UsbmuxError(error)
            if case .closed = mapped { throw UsbmuxError.socketUnavailable("connection cancelled") }
            if case .connectionRefused = mapped { throw UsbmuxError.socketUnavailable("refused by \(socketPath)") }
            throw mapped
        }
        return connection
    }

    private func exchange(_ request: UsbmuxRequest, tag: UInt32, on connection: NWConnection) async throws -> UsbmuxMessage {
        try await connection.sendAll(Usbmux.packet(for: request, tag: tag, progName: progName))
        let (header, message) = try await readPacket(from: connection)
        guard header.tag == tag else { throw UsbmuxError.protocolViolation("tag \(header.tag) for request \(tag)") }
        return message
    }

    private func readPacket(from connection: NWConnection) async throws -> (Usbmux.Header, UsbmuxMessage) {
        let header = try Usbmux.decodeHeader(try await connection.receiveExactly(Usbmux.headerLength))
        let payload = try await connection.receiveExactly(header.payloadLength)
        return (header, try Usbmux.decodeMessage(payload: payload))
    }

    private func listenOnce(continuation: AsyncStream<UsbmuxEvent>.Continuation, established: @Sendable () -> Void) async throws {
        let queue = DispatchQueue(label: "app.greed.usbmux.listen")
        let connection = try await open(queue: queue, timeout: 3)
        defer { connection.cancel() }
        let first = try await withDeadline(3, onExpire: { connection.cancel() }) {
            try await self.exchange(.listen, tag: 1, on: connection)
        }
        guard case .result(let result) = first else { throw UsbmuxError.protocolViolation("expected a result") }
        guard result == .ok else { throw UsbmuxError(result: result) }
        established()
        continuation.yield(.listening)
        while true {
            let (_, message) = try await readPacket(from: connection)
            switch message {
            case .attached(let device): continuation.yield(.attached(device))
            case .detached(let id): continuation.yield(.detached(deviceID: id))
            case .paired(let id): continuation.yield(.paired(deviceID: id))
            case .result, .deviceList, .other: break
            }
        }
    }
}
#endif
