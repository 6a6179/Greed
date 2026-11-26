import Dispatch
import Foundation
import GreedLink
import Network

enum Socks5Error: Error, CustomStringConvertible {
    /// The proxy answered with a non-zero reply code.
    case rejected(UInt8)
    case closed
    case timeout
    case other(String)

    var description: String {
        switch self {
        case .rejected(let rep): "SOCKS5 reply \(String(format: "0x%02X", rep)) (\(Self.name(rep)))"
        case .closed: "proxy closed the connection"
        case .timeout: "timed out"
        case .other(let why): why
        }
    }

    var replyCode: UInt8? {
        if case .rejected(let r) = self { return r }
        return nil
    }

    static func name(_ rep: UInt8) -> String {
        switch rep {
        case 1: "general failure"
        case 2: "not allowed"
        case 3: "network unreachable"
        case 4: "host unreachable"
        case 5: "connection refused"
        case 6: "TTL expired"
        case 7: "command not supported"
        case 8: "address type not supported"
        default: "unknown"
        }
    }
}

/// A minimal SOCKS5 CONNECT client (no authentication) for probing through the forwarder and the phone.
enum Socks5 {
    static let queue = DispatchQueue.global(qos: .userInitiated)

    /// Opens a tunnel to `host:port` through the proxy on loopback `proxyPort`. IPv4 literals go as addresses and
    /// everything else as a domain name, so the phone resolves it.
    static func connect(proxyPort: UInt16, host: String, port: UInt16, timeout: Double) async throws -> (connection: NWConnection, milliseconds: Double) {
        guard let nwPort = NWEndpoint.Port(rawValue: proxyPort) else { throw Socks5Error.other("bad proxy port") }
        let connection = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        let started = ContinuousClock.now
        do {
            try await withDeadline(timeout, onExpire: { connection.cancel() }) {
                try await connection.awaitReady(queue: queue)
                try await connection.sendAll([0x05, 0x01, 0x00])
                let method = try await connection.receiveExactly(2)
                guard method == [0x05, 0x00] else { throw Socks5Error.other("proxy refused the no-auth method") }
                try await connection.sendAll(request(host: host, port: port))
                let head = try await connection.receiveExactly(4)
                guard head[0] == 0x05 else { throw Socks5Error.other("not a SOCKS5 reply") }
                let tail: Int
                switch head[3] {
                case 0x01: tail = 4 + 2
                case 0x04: tail = 16 + 2
                case 0x03:
                    let length = try await connection.receiveExactly(1)
                    tail = Int(length[0]) + 2
                default: throw Socks5Error.other("bad address type in reply")
                }
                _ = try await connection.receiveExactly(tail)
                guard head[1] == 0x00 else { throw Socks5Error.rejected(head[1]) }
            }
        } catch let error as Socks5Error {
            connection.cancel()
            throw error
        } catch StreamError.timeout {
            connection.cancel()
            throw Socks5Error.timeout
        } catch {
            connection.cancel()
            throw Socks5Error.other("\(error)")
        }
        let elapsed = started.duration(to: .now)
        return (connection, Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
    }

    static func request(host: String, port: UInt16) -> [UInt8] {
        var out: [UInt8] = [0x05, 0x01, 0x00]
        let octets = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        if octets.count == 4, host.split(separator: ".").count == 4 {
            out += [0x01] + octets
        } else {
            let name = Array(host.utf8)
            out += [0x03, UInt8(min(name.count, 255))] + name.prefix(255)
        }
        out += [UInt8(port >> 8), UInt8(port & 0xFF)]
        return out
    }
}
