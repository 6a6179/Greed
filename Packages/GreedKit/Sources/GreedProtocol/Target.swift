public enum TargetHost: Sendable, Hashable, CustomStringConvertible {
    case ip(IPAddress)
    case domain(String)

    public var description: String {
        switch self {
        case .ip(let ip): ip.description
        case .domain(let name): name
        }
    }
}

/// Where a client wants to connect. Names are carried as names so the phone resolves them.
public struct Target: Sendable, Hashable, CustomStringConvertible {
    public var host: TargetHost
    public var port: UInt16

    public init(host: TargetHost, port: UInt16) {
        self.host = host
        self.port = port
    }

    public var description: String {
        if case .ip(.v6(let a)) = host { return "[\(a)]:\(port)" }
        return "\(host):\(port)"
    }

    public enum ParseError: Error, Sendable, Equatable {
        case emptyHost
        case invalidHost
        /// Looks like a number (`2130706433`, `0x7f.1`, `10.1`) that a resolver might read as an IPv4 address.
        case ambiguousNumericHost
        case invalidPort
    }

    /// Turns the text of a host into a literal or a validated name.
    /// Strings that `inet_pton` accepts become literals so the target guard sees the real address;
    /// numeric-looking names that only `inet_aton` would accept are rejected outright.
    public static func parseHost(_ text: String) -> Result<TargetHost, ParseError> {
        if text.isEmpty { return .failure(.emptyHost) }
        if let ip = IPAddress(string: text) { return .success(.ip(ip)) }
        if text.contains(":") { return .failure(.invalidHost) }

        let utf8 = Array(text.utf8)
        guard utf8.count <= Wire.Limits.domainCap + 1 else { return .failure(.invalidHost) }
        var name = utf8[...]
        if name.last == UInt8(ascii: ".") { name = name.dropLast() }
        guard !name.isEmpty, name.count <= Wire.Limits.domainCap else { return .failure(.invalidHost) }

        let labels = name.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        for label in labels {
            guard (1...63).contains(label.count) else { return .failure(.invalidHost) }
            for c in label {
                // Controls, space, DEL, and characters that make a string a URL or path rather than a host name.
                if c <= 0x20 || c == 0x7f { return .failure(.invalidHost) }
                switch c {
                case UInt8(ascii: "/"), UInt8(ascii: "\\"), UInt8(ascii: "@"), UInt8(ascii: "%"),
                     UInt8(ascii: "?"), UInt8(ascii: "#"), UInt8(ascii: "["), UInt8(ascii: "]"),
                     UInt8(ascii: "*"), UInt8(ascii: "<"), UInt8(ascii: ">"), UInt8(ascii: "\""):
                    return .failure(.invalidHost)
                default: break
                }
            }
        }
        guard String(validating: utf8, as: UTF8.self) != nil else { return .failure(.invalidHost) }

        if let last = labels.last, looksNumeric(last) { return .failure(.ambiguousNumericHost) }
        return .success(.domain(text))
    }

    private static func looksNumeric(_ label: ArraySlice<UInt8>) -> Bool {
        if label.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) { return true }
        if label.count >= 2, label[label.startIndex] == UInt8(ascii: "0"), (label[label.startIndex + 1] | 0x20) == UInt8(ascii: "x") {
            return label.dropFirst(2).allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || (($0 | 0x20) >= 0x61 && ($0 | 0x20) <= 0x66) }
        }
        return false
    }

    /// Parses `host`, `host:port`, `[v6]` or `[v6]:port`. A missing port falls back to `defaultPort`, or fails when none is given.
    public static func parseAuthority(_ text: String, defaultPort: UInt16?) -> Result<Target, ParseError> {
        var hostText: Substring
        var portText: Substring?
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return .failure(.invalidHost) }
            hostText = text[text.index(after: text.startIndex)..<close]
            let rest = text[text.index(after: close)...]
            if rest.isEmpty {
                portText = nil
            } else if rest.hasPrefix(":") {
                portText = rest.dropFirst()
            } else {
                return .failure(.invalidHost)
            }
            guard let v6 = IPv6Address(string: String(hostText)) else { return .failure(.invalidHost) }
            return resolvePort(portText, default: defaultPort).map { Target(host: .ip(.v6(v6)), port: $0) }
        }
        if let colon = text.firstIndex(of: ":") {
            if text[text.index(after: colon)...].contains(":") { return .failure(.invalidHost) }
            hostText = text[..<colon]
            portText = text[text.index(after: colon)...]
        } else {
            hostText = Substring(text)
            portText = nil
        }
        switch parseHost(String(hostText)) {
        case .failure(let e): return .failure(e)
        case .success(let host):
            return resolvePort(portText, default: defaultPort).map { Target(host: host, port: $0) }
        }
    }

    private static func resolvePort(_ text: Substring?, default def: UInt16?) -> Result<UInt16, ParseError> {
        guard let text else {
            if let def { return .success(def) }
            return .failure(.invalidPort)
        }
        guard (1...5).contains(text.utf8.count), text.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let port = UInt16(text), port != 0 else { return .failure(.invalidPort) }
        return .success(port)
    }
}
