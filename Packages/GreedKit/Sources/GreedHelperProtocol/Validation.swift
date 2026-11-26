/// Argument validation. The helper accepts a port and a short list of bypass patterns and nothing else: no paths,
/// commands, hostnames or config blobs ever come from the client.
public enum HelperValidation {
    public static func validatePort(_ value: Int) throws -> UInt16 {
        guard HelperProtocolInfo.socksPortRange.contains(value) else {
            throw HelperProtocolError(.badParams, "socksPort must be between \(HelperProtocolInfo.socksPortRange.lowerBound) and \(HelperProtocolInfo.socksPortRange.upperBound)")
        }
        return UInt16(value)
    }

    /// Characters allowed in a bypass entry: `A-Za-z0-9.*:/_-`.
    private static func isAllowedBypassByte(_ b: UInt8) -> Bool {
        switch b {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return true
        case UInt8(ascii: "."), UInt8(ascii: "*"), UInt8(ascii: ":"), UInt8(ascii: "/"), UInt8(ascii: "_"), UInt8(ascii: "-"): return true
        default: return false
        }
    }

    /// An entry that would let everything bypass the proxy. A same-user process must not be able to switch the proxy
    /// off by adding one of these to the exceptions list.
    static func isForbiddenWildcard(_ entry: String) -> Bool {
        if entry.allSatisfy({ $0 == "*" || $0 == "." }) { return true }
        if entry == "0.0.0.0/0" || entry == "::/0" { return true }
        guard let slash = entry.lastIndex(of: "/") else { return false }
        guard let prefix = Int(entry[entry.index(after: slash)...]) else { return false }
        let address = entry[..<slash]
        if prefix == 0 { return true }
        // fc00::/7 (ULA) is the broadest range anyone has a reason to exempt.
        if address.contains(":") { return prefix < 7 }
        return prefix < 8
    }

    public static func validateBypassEntry(_ entry: String) throws {
        let bytes = Array(entry.utf8)
        guard (1...HelperProtocolInfo.maxBypassLength).contains(bytes.count), bytes.allSatisfy(isAllowedBypassByte) else {
            throw HelperProtocolError(.badParams, "bypass entry must be 1-\(HelperProtocolInfo.maxBypassLength) characters from A-Za-z0-9.*:/_-")
        }
        guard !isForbiddenWildcard(entry) else {
            throw HelperProtocolError(.badParams, "bypass entry '\(entry)' would bypass everything")
        }
    }

    public static func validateBypass(_ entries: [String]) throws -> [String] {
        guard entries.count <= HelperProtocolInfo.maxBypassEntries else {
            throw HelperProtocolError(.badParams, "at most \(HelperProtocolInfo.maxBypassEntries) bypass entries")
        }
        for entry in entries { try validateBypassEntry(entry) }
        return entries
    }

    /// `major` of a `1`, `1.2` or `1.2.3` style version, nil when it is not one.
    public static func majorVersion(of version: String) -> Int? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 6, part.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(part) else { return nil }
            numbers.append(n)
        }
        return numbers[0]
    }
}

public struct ProxyParams: Equatable, Sendable {
    public let socksPort: UInt16
    public let extraBypass: [String]

    public init(socksPort: Int, extraBypass: [String] = []) throws {
        self.socksPort = try HelperValidation.validatePort(socksPort)
        self.extraBypass = try HelperValidation.validateBypass(extraBypass)
    }
}

public struct TunnelParams: Equatable, Sendable {
    public let socksPort: UInt16

    public init(socksPort: Int) throws {
        self.socksPort = try HelperValidation.validatePort(socksPort)
    }
}
