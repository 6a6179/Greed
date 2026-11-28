public enum ControlRoute: String, Sendable, Hashable, CaseIterable {
    case ping, status, survey, selftest, config, mark, log, export, time

    /// Methods the route answers. `config` takes both GET and PUT.
    public var allowedMethods: [String] {
        switch self {
        case .ping, .status, .survey, .log, .export, .time: ["GET"]
        case .selftest, .mark: ["POST"]
        case .config: ["GET", "PUT"]
        }
    }

    /// Only a peer on loopback (the cable) may call these. A device on the hotspot gets the routes the Mac's link
    /// needs over it and nothing else.
    public var loopbackOnly: Bool {
        switch self {
        case .ping, .status, .time: false
        default: true
        }
    }

    public var path: String { Wire.controlPathPrefix + rawValue }
}

/// A complete control request as the handshake machine surfaces it.
public struct ControlRequest: Sendable, Equatable {
    public var head: HTTPHead
    public var body: [UInt8]

    public init(head: HTTPHead, body: [UInt8]) {
        self.head = head
        self.body = body
    }

    public var method: String { head.method }

    /// Path without the query string.
    public var path: String {
        if let q = head.target.firstIndex(of: "?") { return String(head.target[..<q]) }
        return head.target
    }

    public var query: [String: String] {
        guard let q = head.target.firstIndex(of: "?") else { return [:] }
        var out: [String: String] = [:]
        for pair in head.target[head.target.index(after: q)...].split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let key = kv.first, !key.isEmpty else { continue }
            out[ControlAPI.percentDecode(String(key))] = ControlAPI.percentDecode(kv.count > 1 ? String(kv[1]) : "")
        }
        return out
    }

    public func validate() -> ControlValidation.Verdict { ControlValidation.validate(head) }

    public func resolve() -> ControlRouteMatch { ControlAPI.resolve(method: method, path: path) }
}

/// What `POST /selftest` may ask for, in its query: `speed=1&speedBytes=N&speedSeconds=S`. Every item is optional and a
/// bare POST means no speed test, so an old Mac still gets today's behaviour and an old phone, which never reads the
/// query, runs without one. Out-of-range numbers are clamped and unreadable ones fall back to the default, so a typo
/// cannot break the self-test. The limits keep the whole self-test inside the phone's 60 s control deadline.
public struct SelftestRequest: Sendable, Equatable {
    public static let defaultSpeedBytes = 10_000_000
    public static let speedBytesRange = 1_000_000...50_000_000
    public static let defaultSpeedSeconds = 12
    public static let speedSecondsRange = 3...20

    public var speed: Bool
    public var speedBytes: Int
    public var speedSeconds: Int

    public init(speed: Bool = false, speedBytes: Int = defaultSpeedBytes, speedSeconds: Int = defaultSpeedSeconds) {
        self.speed = speed
        self.speedBytes = min(max(speedBytes, Self.speedBytesRange.lowerBound), Self.speedBytesRange.upperBound)
        self.speedSeconds = min(max(speedSeconds, Self.speedSecondsRange.lowerBound), Self.speedSecondsRange.upperBound)
    }

    public init(query: [String: String]) {
        self.init(
            speed: query["speed"] == "1",
            speedBytes: query["speedBytes"].flatMap { Int($0) } ?? Self.defaultSpeedBytes,
            speedSeconds: query["speedSeconds"].flatMap { Int($0) } ?? Self.defaultSpeedSeconds
        )
    }

    /// The query string for the request, or nil when no speed test is wanted: the request is then byte for byte what
    /// an older Mac sends.
    public var queryString: String? {
        speed ? "speed=1&speedBytes=\(speedBytes)&speedSeconds=\(speedSeconds)" : nil
    }
}

public enum ControlRouteMatch: Sendable, Equatable {
    case route(ControlRoute)
    case notFound
    case methodNotAllowed(allowed: [String])
}

public enum ControlAPI {
    public static func resolve(method: String, path: String) -> ControlRouteMatch {
        guard path.hasPrefix(Wire.controlPathPrefix) else { return .notFound }
        let name = String(path.dropFirst(Wire.controlPathPrefix.count))
        guard let route = ControlRoute(rawValue: name) else { return .notFound }
        guard route.allowedMethods.contains(method) else { return .methodNotAllowed(allowed: route.allowedMethods) }
        return .route(route)
    }

    static func percentDecode(_ text: String) -> String {
        var out: [UInt8] = []
        let bytes = Array(text.utf8)
        var i = 0
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "%"), i + 2 < bytes.count,
               let hi = hexValue(bytes[i + 1]), let lo = hexValue(bytes[i + 2]) {
                out.append(UInt8(hi << 4 | lo))
                i += 3
            } else if bytes[i] == UInt8(ascii: "+") {
                out.append(0x20)
                i += 1
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func hexValue(_ b: UInt8) -> Int? {
        switch b {
        case 0x30...0x39: Int(b - 0x30)
        case 0x41...0x46: Int(b - 0x41 + 10)
        case 0x61...0x66: Int(b - 0x61 + 10)
        default: nil
        }
    }
}

/// The checks every control request must pass before it reaches a handler. Browsers always send `Origin` or
/// `Sec-Fetch-*` on cross-site requests and DNS-rebinding pages carry a foreign `Host`, so these three together
/// keep web pages out. Our own clients send none of the forbidden headers.
public enum ControlValidation {
    public enum Reason: Sendable, Equatable {
        case missingControlHeader
        case wrongControlHeaderValue
        case missingHost
        case duplicateHost
        case hostNotAllowed
        case originPresent
        case fetchMetadataPresent
    }

    public enum Verdict: Sendable, Equatable {
        case allowed
        /// Answer 403 and close.
        case forbidden(Reason)

        public var isAllowed: Bool { self == .allowed }
    }

    public static func validate(_ head: HTTPHead) -> Verdict {
        if head.hasHeader(named: "Origin") { return .forbidden(.originPresent) }
        if head.headers.contains(where: { $0.name.lowercasedASCII().hasPrefix("sec-fetch-") }) {
            return .forbidden(.fetchMetadataPresent)
        }

        let control = head.values(of: Wire.controlHeaderName)
        guard let first = control.first else { return .forbidden(.missingControlHeader) }
        guard control.count == 1, first == Wire.controlHeaderValue else { return .forbidden(.wrongControlHeaderValue) }

        let hosts = head.values(of: "Host")
        guard let host = hosts.first else { return .forbidden(.missingHost) }
        guard hosts.count == 1 else { return .forbidden(.duplicateHost) }
        guard let name = hostName(fromHostHeader: host),
              Wire.controlAllowedHosts.contains(name.lowercasedASCII()) else { return .forbidden(.hostNotAllowed) }
        return .allowed
    }

    /// The host part of a `Host` header value with the port removed: `127.0.0.1:41080` gives `127.0.0.1`,
    /// `[::1]:41080` gives `[::1]`. Nil for values with no usable host.
    public static func hostName(fromHostHeader value: String) -> String? {
        let v = value.trimmingASCIISpaceString()
        guard !v.isEmpty else { return nil }
        if v.hasPrefix("[") {
            guard let close = v.firstIndex(of: "]") else { return nil }
            let rest = v[v.index(after: close)...]
            guard rest.isEmpty || (rest.hasPrefix(":") && isPort(rest.dropFirst())) else { return nil }
            return String(v[...close])
        }
        let parts = v.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, let host = parts.first, !host.isEmpty else { return nil }
        if parts.count == 2, !isPort(parts[1]) { return nil }
        return String(host)
    }

    private static func isPort(_ text: Substring) -> Bool {
        !text.isEmpty && text.count <= 5 && text.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }
}

extension String {
    func trimmingASCIISpaceString() -> String { String(Substring(self).trimmingASCIISpace()) }
}
