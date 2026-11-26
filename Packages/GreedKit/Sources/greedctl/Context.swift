import Foundation
import GreedLink
import GreedProtocol

/// A failure to report to the user, with the exit code to use.
struct CommandFailure: Error, CustomStringConvertible {
    var description: String
    var code: Int32

    init(_ description: String, code: Int32 = 1) {
        self.description = description
        self.code = code
    }
}

/// What every command needs to know about how to reach the phone.
struct Context {
    let args: Arguments
    let out: Output

    init(_ args: Arguments) {
        self.args = args
        out = Output(args)
    }

    var usbmux: UsbmuxClient {
        UsbmuxClient(socketPath: args.value("socket") ?? UsbmuxClient.defaultSocketPath())
    }

    /// Throws a usage error (exit 2) for a bad value instead of quietly probing the default port.
    var phonePort: UInt16 {
        get throws {
            guard let port = try args.port("phone-port") else { return Wire.phoneProxyPort }
            guard port != 0 else { throw Arguments.UsageError(description: "--phone-port must be 1 to 65535") }
            return port
        }
    }

    /// The attached USB device to talk to: the one named by `--udid`, else the only one.
    func resolveDevice() async throws -> UsbmuxDevice {
        let devices: [UsbmuxDevice]
        do {
            devices = try await usbmux.listDevices()
        } catch {
            throw CommandFailure("usbmuxd: \(error)", code: 2)
        }
        if let wanted = args.value("udid") {
            guard let match = devices.first(where: { $0.serialNumber == wanted }) else {
                throw CommandFailure("no attached USB device matches --udid (\(devices.count) attached)", code: 2)
            }
            return match
        }
        switch devices.count {
        case 0: throw CommandFailure("no USB device attached (connect and unlock the iPhone, tap Trust)", code: 2)
        case 1: return devices[0]
        default:
            let list = devices.map { out.udid($0.serialNumber) }.joined(separator: ", ")
            throw CommandFailure("\(devices.count) devices attached (\(list)); pass --udid", code: 2)
        }
    }

    /// `--tcp HOST:PORT` talks straight to a phone listener (a simulator or `fake-phone`), otherwise usbmux.
    func dialer() async throws -> PhoneDialer {
        if let tcp = args.value("tcp") {
            let parts = tcp.split(separator: ":")
            guard let last = parts.last, let port = UInt16(last) else { throw CommandFailure("--tcp expects HOST:PORT or PORT", code: 2) }
            let host = parts.count > 1 ? parts.dropLast().joined(separator: ":") : "127.0.0.1"
            return .tcp(host: host, port: port)
        }
        let device = try await resolveDevice()
        return .usbmux(client: usbmux, deviceID: device.deviceID, port: try phonePort)
    }

    func phoneClient(deadline: Double = 10) async throws -> PhoneClient {
        PhoneClient(dialer: try await dialer(), deadline: deadline)
    }

    /// Runs `body` with a local SOCKS5 port that reaches the phone: the one in `--proxy`, or a private forwarder that lives
    /// for the duration of the call.
    func withProxy<T>(_ body: (UInt16) async throws -> T) async throws -> T {
        if let proxy = args.value("proxy") {
            guard let port = proxy.split(separator: ":").last.flatMap({ UInt16($0) }) else {
                throw CommandFailure("--proxy expects PORT or 127.0.0.1:PORT", code: 2)
            }
            return try await body(port)
        }
        let forwarder = LinkForwarder(dialer: try await dialer())
        let port: UInt16
        do {
            port = try await forwarder.start(preferredPort: 0)
        } catch {
            throw CommandFailure("could not start a private forwarder: \(error)", code: 2)
        }
        defer { forwarder.stop() }
        return try await body(port)
    }
}

func describe(_ error: any Error) -> String {
    if let e = error as? PhoneClientError { return e.description }
    if let e = error as? UsbmuxError { return e.description }
    if let e = error as? CommandFailure { return e.description }
    return "\(error)"
}
