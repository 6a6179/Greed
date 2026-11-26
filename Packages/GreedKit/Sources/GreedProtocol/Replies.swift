public enum ProxyProtocol: Sendable, Hashable {
    case socks5
    /// SOCKS4 and SOCKS4a share replies.
    case socks4
    case httpConnect
    /// Absolute-form request forwarded as origin-form, one request per connection.
    case httpForward
}

/// Why a connect attempt did not produce a usable upstream. Each case maps to one SOCKS5 REP and one HTTP status.
public enum ConnectFailure: Sendable, Hashable {
    case refused
    case networkUnreachable
    case hostUnreachable
    case timedOut
    case dnsFailure
    case policyDenied
    /// Cellular Data is off for the app, or the required interface is not available.
    case cellularUnavailable
    case general
    case overCapacity

    public var socks5Reply: Socks5Reply {
        switch self {
        case .refused: .connectionRefused
        case .networkUnreachable, .cellularUnavailable: .networkUnreachable
        case .hostUnreachable, .timedOut, .dnsFailure: .hostUnreachable
        case .policyDenied: .notAllowed
        case .general, .overCapacity: .generalFailure
        }
    }

    public var httpStatus: Int {
        switch self {
        case .refused, .dnsFailure, .hostUnreachable, .general: 502
        case .networkUnreachable, .cellularUnavailable, .overCapacity: 503
        case .timedOut: 504
        case .policyDenied: 403
        }
    }
}

public enum Socks5Reply: UInt8, Sendable, Hashable, CaseIterable {
    case succeeded = 0x00
    case generalFailure = 0x01
    case notAllowed = 0x02
    case networkUnreachable = 0x03
    case hostUnreachable = 0x04
    case connectionRefused = 0x05
    case ttlExpired = 0x06
    case commandNotSupported = 0x07
    case addressTypeNotSupported = 0x08
}

public enum Socks4Reply: UInt8, Sendable, Hashable, CaseIterable {
    case granted = 0x5A
    case rejected = 0x5B
    case identdUnreachable = 0x5C
    case identdMismatch = 0x5D
}

public enum Replies {
    // MARK: SOCKS5

    /// Method selection reply: `05 00` (no authentication).
    public static let socks5NoAuth: [UInt8] = [0x05, 0x00]
    /// Method selection reply: `05 FF` (no acceptable method).
    public static let socks5NoAcceptableMethod: [UInt8] = [0x05, 0xFF]

    /// `05 REP 00 ATYP BND.ADDR BND.PORT`. The default bound address is 0.0.0.0:0, which is what clients expect from a proxy
    /// that does not report its upstream socket.
    public static func socks5(_ rep: Socks5Reply, bound: IPAddress = .v4(IPv4Address(0)), port: UInt16 = 0) -> [UInt8] {
        var out: [UInt8] = [0x05, rep.rawValue, 0x00]
        switch bound {
        case .v4(let a): out.append(0x01); out += a.bytes
        case .v6(let a): out.append(0x04); out += a.bytes
        }
        out += [UInt8(port >> 8), UInt8(port & 0xff)]
        return out
    }

    // MARK: SOCKS4

    /// `00 CD DSTPORT DSTIP`, with the port and address zeroed as most servers do.
    public static func socks4(_ code: Socks4Reply, port: UInt16 = 0, address: IPv4Address = IPv4Address(0)) -> [UInt8] {
        [0x00, code.rawValue, UInt8(port >> 8), UInt8(port & 0xff)] + address.bytes
    }

    // MARK: HTTP

    public static let httpConnectEstablished: [UInt8] = Array("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)

    public static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: "OK"
        case 400: "Bad Request"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 411: "Length Required"
        case 413: "Content Too Large"
        case 421: "Misdirected Request"
        case 431: "Request Header Fields Too Large"
        case 500: "Internal Server Error"
        case 501: "Not Implemented"
        case 502: "Bad Gateway"
        case 503: "Service Unavailable"
        case 504: "Gateway Timeout"
        default: "Status"
        }
    }

    /// A complete response with `Connection: close` and a correct `Content-Length`. It carries no identifying headers
    /// and never any CORS headers.
    public static func http(
        status: Int,
        headers: [HTTPHeader] = [],
        body: [UInt8] = []
    ) -> [UInt8] {
        var text = "HTTP/1.1 \(status) \(reasonPhrase(for: status))\r\n"
        for h in headers { text += "\(h.name): \(h.value)\r\n" }
        text += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Array(text.utf8) + body
    }

    /// JSON response for the control API.
    public static func json(status: Int = 200, body: [UInt8]) -> [UInt8] {
        http(status: status, headers: [
            HTTPHeader(name: "Content-Type", value: Wire.controlContentType),
            HTTPHeader(name: "Cache-Control", value: "no-store"),
        ], body: body)
    }

    // MARK: By protocol

    /// What the client is sent once the upstream is connected and approved. Empty for plain HTTP forwarding,
    /// where the upstream's own response flows back.
    public static func success(for proto: ProxyProtocol, bound: IPAddress = .v4(IPv4Address(0)), port: UInt16 = 0) -> [UInt8] {
        switch proto {
        case .socks5: socks5(.succeeded, bound: bound, port: port)
        case .socks4: socks4(.granted)
        case .httpConnect: httpConnectEstablished
        case .httpForward: []
        }
    }

    public static func failure(for proto: ProxyProtocol, _ failure: ConnectFailure) -> [UInt8] {
        switch proto {
        case .socks5: socks5(failure.socks5Reply)
        case .socks4: socks4(.rejected)
        case .httpConnect, .httpForward: http(status: failure.httpStatus)
        }
    }
}
