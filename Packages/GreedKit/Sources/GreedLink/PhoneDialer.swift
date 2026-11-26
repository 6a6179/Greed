#if os(macOS)
import Dispatch
import Foundation
import Network

/// Opens a byte stream to the phone's proxy port. The returned connection is ready and was started on `queue`, which
/// is what `Relay` needs. Failures are `UsbmuxError`s whichever transport is behind it, so callers classify one way.
public struct PhoneDialer: Sendable {
    public var label: String
    public var dial: @Sendable (_ queue: DispatchQueue) async throws -> NWConnection

    public init(label: String, dial: @escaping @Sendable (_ queue: DispatchQueue) async throws -> NWConnection) {
        self.label = label
        self.dial = dial
    }

    /// The product path: usbmux `Connect` to the phone's port.
    public static func usbmux(client: UsbmuxClient, deviceID: Int, port: UInt16, timeout: Double = 5) -> PhoneDialer {
        PhoneDialer(label: "usbmux device \(deviceID) port \(port)") { queue in
            try await client.connect(deviceID: deviceID, port: port, queue: queue, timeout: timeout)
        }
    }

    /// Straight TCP, for talking to a phone listener on this machine (the simulator or `greedctl fake-phone`).
    public static func tcp(host: String, port: UInt16, timeout: Double = 5) -> PhoneDialer {
        PhoneDialer(label: "tcp \(host):\(port)") { queue in
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw UsbmuxError.protocolViolation("port 0") }
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            do {
                try await withDeadline(timeout, onExpire: { connection.cancel() }) {
                    try await connection.awaitReady(queue: queue)
                }
            } catch {
                connection.cancel()
                throw UsbmuxError(error)
            }
            return connection
        }
    }
}
#endif
