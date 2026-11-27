#if os(macOS)
import Darwin
import Foundation
import Network
import Synchronization

/// A finished connection that an `NWListener` in this process accepted, left behind for a test to meet.
///
/// By experiment on macOS 26: after a listener in this process has accepted a connection whose far end was
/// 127.0.0.1:B, a new `NWConnection` to 127.0.0.1:B that sets `requiredInterfaceType = .loopback` goes to
/// `.waiting` with "address in use" for about 30 seconds, whether or not anything listens on B. The same connection
/// with no interface requirement, and a plain socket, connect normally. The memory seems to be the process's own: in one
/// separate run a listener in another process that accepted the same connection did not cause it.
///
/// `build()` makes that state on purpose, with a port B that nothing else in the run is likely to be given, so a test
/// can start whatever it checks on B and see whether it still works.
public final class LeftoverFlow: Sendable {
    /// The far end of the finished connection: the port the next listener, client or probe is pointed at.
    public let port: UInt16
    private let listener: NWListener

    private init(port: UInt16, listener: NWListener) {
        self.port = port
        self.listener = listener
    }

    /// Stops the listener that accepted the connection. Call it when the test is done.
    public func finish() { listener.cancel() }

    /// Builds the state, trying other ports for B when the one picked is taken. Throws when it cannot.
    public static func build() async throws -> LeftoverFlow {
        var lastError = "no attempt"
        for _ in 0..<8 {
            // Outside 49152-65535, where both the system's client ports and listeners on any port are handed out, so
            // no other test is likely to be given B while this one is using it.
            let wanted = UInt16.random(in: 30_000..<40_000)
            let accepted = Mutex<[NWConnection]>([])
            let queue = DispatchQueue(label: "app.greed.leftover-flow")
            let parameters = NWParameters.tcp
            parameters.requiredInterfaceType = .loopback
            let listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { connection in
                connection.start(queue: queue)
                accepted.withLock { $0.append(connection) }
            }
            let listenerPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
                let once = Mutex(false)
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if once.withLock({ let was = $0; $0 = true; return !was }) { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                    case .failed(let error):
                        if once.withLock({ let was = $0; $0 = true; return !was }) { continuation.resume(throwing: error) }
                    default:
                        break
                    }
                }
                listener.start(queue: queue)
            }
            let client = socket(AF_INET, SOCK_STREAM, 0)
            guard client >= 0 else { listener.cancel(); throw LeftoverFlowError("no socket") }
            var local = loopbackAddress(wanted)
            let bound = withUnsafePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            guard bound == 0 else {
                lastError = "bind to \(wanted): \(String(cString: strerror(errno)))"
                close(client)
                listener.cancel()
                continue
            }
            var remote = loopbackAddress(listenerPort)
            let connected = withUnsafePointer(to: &remote) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            guard connected == 0 else {
                lastError = "connect to \(listenerPort): \(String(cString: strerror(errno)))"
                close(client)
                listener.cancel()
                continue
            }
            var waited = 0
            while accepted.withLock({ $0.isEmpty }), waited < 200 {
                try await Task.sleep(for: .milliseconds(10))
                waited += 1
            }
            guard let connection = accepted.withLock({ $0.first }) else {
                lastError = "the listener never accepted"
                close(client)
                listener.cancel()
                continue
            }
            // The listener's side closes first and the client sees the end before it closes, which is the order a
            // proxy engine and a test origin close in.
            connection.cancel()
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var byte: UInt8 = 0
            _ = read(client, &byte, 1)
            close(client)
            return LeftoverFlow(port: wanted, listener: listener)
        }
        throw LeftoverFlowError("could not build the state: \(lastError)")
    }

    /// Whether a connection to 127.0.0.1:`port` that requires the loopback interface type is refused with "address in
    /// use", which is the state `build()` leaves. The connection is cancelled before this returns.
    public static func loopbackTypeConnectIsRefused(port: UInt16) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let connection = NWConnection(host: "127.0.0.1", port: nwPort, using: parameters)
        let verdict = Mutex<Bool?>(nil)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: verdict.withLock { if $0 == nil { $0 = false } }
            case .waiting(let error), .failed(let error):
                if case .posix(.EADDRINUSE) = error { verdict.withLock { if $0 == nil { $0 = true } } } else { verdict.withLock { if $0 == nil { $0 = false } } }
            default: break
            }
        }
        connection.start(queue: DispatchQueue(label: "app.greed.leftover-flow-probe"))
        for _ in 0..<200 {
            if verdict.withLock({ $0 }) != nil { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        connection.stateUpdateHandler = nil
        connection.cancel()
        return verdict.withLock { $0 } ?? false
    }

    private static func loopbackAddress(_ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        return address
    }
}

public struct LeftoverFlowError: Error, CustomStringConvertible {
    public var description: String
    init(_ text: String) { description = text }
}
#endif
