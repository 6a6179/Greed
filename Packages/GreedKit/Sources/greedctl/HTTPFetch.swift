import Dispatch
import Foundation
import GreedLink
import Network

struct FetchResult: Codable, Sendable {
    var ok: Bool
    var status: Int?
    var bytes: Int
    var seconds: Double
    /// Bytes per second over the part of the transfer after the warm-up, or over all of it when there was none.
    var bytesPerSecond: Double
    var connectMilliseconds: Double?
    var firstByteMilliseconds: Double?
    var error: String?
}

/// Plain-HTTP GET through the SOCKS5 proxy, counting bytes against the clock. HTTPS targets are not supported: the
/// probes need only a byte source, and an `http://` URL gives one without a TLS stack.
enum HTTPFetch {
    struct Target {
        var host: String
        var port: UInt16
        var path: String

        init(url: String) throws {
            guard let components = URLComponents(string: url), components.scheme == "http", let host = components.host else {
                throw CommandFailure("URL must be plain http:// (got \(url)); https is not supported by this probe", code: 2)
            }
            self.host = host
            port = UInt16(components.port ?? 80)
            var path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
            if let query = components.percentEncodedQuery { path += "?\(query)" }
            self.path = path
        }

        var hostHeader: String { port == 80 ? host : "\(host):\(port)" }
    }

    /// Reads at most `maxBytes` body bytes and for at most `duration` seconds. A transfer cut by either limit counts
    /// as complete; a transfer that ends early on its own or fails does not, unless no limit was set and the server finished.
    static func get(
        _ target: Target, proxyPort: UInt16, maxBytes: Int? = nil, duration: Double? = nil, warmup: Double = 0, connectTimeout: Double = 20,
        userAgent: String = "greedctl"
    ) async -> FetchResult {
        let started = ContinuousClock.now
        func since() -> Double {
            let d = started.duration(to: .now)
            return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        }
        var result = FetchResult(ok: false, status: nil, bytes: 0, seconds: 0, bytesPerSecond: 0)
        let tunnel: (connection: NWConnection, milliseconds: Double)
        do {
            tunnel = try await Socks5.connect(proxyPort: proxyPort, host: target.host, port: target.port, timeout: connectTimeout)
        } catch {
            result.error = "\(error)"
            result.seconds = since()
            return result
        }
        let connection = tunnel.connection
        defer { connection.cancel() }
        result.connectMilliseconds = tunnel.milliseconds

        let requestStart = since()
        let request = "GET \(target.path) HTTP/1.1\r\nHost: \(target.hostHeader)\r\nUser-Agent: \(userAgent)\r\nAccept: */*\r\nConnection: close\r\n\r\n"
        do {
            try await connection.sendAll(Array(request.utf8))
        } catch {
            result.error = "send failed: \(error)"
            result.seconds = since()
            return result
        }

        var head: [UInt8] = []
        var headDone = false
        var bytesAtWarmup: Int?
        var timeAtWarmup = 0.0
        var cutByLimit = false
        var ended = false
        let limit = duration.map { requestStart + $0 }

        loop: while true {
            let chunk: [UInt8]?
            do {
                if let limit {
                    let remaining = limit - since()
                    if remaining <= 0 { cutByLimit = true; break loop }
                    chunk = try await withDeadline(remaining, onExpire: { connection.cancel() }) { try await connection.receiveSome(max: 256 * 1024) }
                } else {
                    chunk = try await connection.receiveSome(max: 256 * 1024)
                }
            } catch StreamError.timeout {
                cutByLimit = true
                break loop
            } catch {
                result.error = "read failed: \(error)"
                break loop
            }
            guard let chunk else { ended = true; break loop }
            if chunk.isEmpty { continue }
            var body = chunk[...]
            if !headDone {
                head += chunk
                guard let end = head.firstRange(of: [13, 10, 13, 10]) else {
                    if head.count > 64 * 1024 { result.error = "response header too large"; break loop }
                    continue
                }
                let text = String(decoding: head[..<end.lowerBound], as: UTF8.self)
                let status = text.split(separator: " ").dropFirst().first.flatMap { Int($0) }
                result.status = status
                result.firstByteMilliseconds = (since() - requestStart) * 1000
                headDone = true
                body = head[end.upperBound...]
                head = []
            }
            result.bytes += body.count
            if bytesAtWarmup == nil, since() - requestStart >= warmup {
                bytesAtWarmup = result.bytes
                timeAtWarmup = since()
            }
            if let maxBytes, result.bytes >= maxBytes {
                cutByLimit = true
                break loop
            }
        }

        let end = since()
        result.seconds = end - requestStart
        let startBytes = bytesAtWarmup ?? 0
        let startTime = bytesAtWarmup == nil ? requestStart : timeAtWarmup
        let window = end - startTime
        result.bytesPerSecond = window > 0 ? Double(result.bytes - startBytes) / window : 0
        if result.error == nil {
            if let status = result.status, !(200..<300).contains(status) {
                result.error = "HTTP \(status)"
            } else if !headDone {
                result.error = "no response"
            } else if ended || cutByLimit {
                if let maxBytes, result.bytes < maxBytes, !cutByLimit { result.error = "ended after \(result.bytes) of \(maxBytes) bytes" }
            }
        }
        result.ok = result.error == nil
        return result
    }
}
