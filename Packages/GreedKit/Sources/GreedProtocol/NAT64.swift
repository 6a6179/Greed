/// RFC 6052 IPv4-embedded IPv6 prefix.
public struct NAT64Prefix: Sendable, Hashable {
    public static let validLengths = [32, 40, 48, 56, 64, 96]

    /// Network bits of the prefix; bits past `length` are zero.
    public let prefix: IPv6Address
    public let length: Int

    /// 64:ff9b::/96
    public static let wellKnown = NAT64Prefix(IPv6Address(string: "64:ff9b::")!, length: 96)!

    public init?(_ address: IPv6Address, length: Int) {
        guard Self.validLengths.contains(length) else { return nil }
        // RFC 6052: bits 64-71 are reserved and zero, which a /96 prefix would otherwise carry through unchecked.
        if length == 96 && address.bytes[8] != 0 { return nil }
        var b = address.bytes
        let wholeBytes = length / 8
        for i in wholeBytes..<16 { b[i] = 0 }
        self.prefix = IPv6Address(bytes: b)!
        self.length = length
    }

    /// Byte offsets (in the 16-byte address) that carry the four IPv4 octets, skipping the reserved "u" octet at index 8.
    private var embeddedOffsets: [Int] {
        switch length {
        case 32: [4, 5, 6, 7]
        case 40: [5, 6, 7, 9]
        case 48: [6, 7, 9, 10]
        case 56: [7, 9, 10, 11]
        case 64: [9, 10, 11, 12]
        default: [12, 13, 14, 15]
        }
    }

    public func synthesize(_ v4: IPv4Address) -> IPv6Address {
        var b = prefix.bytes
        for (octet, offset) in zip(v4.bytes, embeddedOffsets) { b[offset] = octet }
        return IPv6Address(bytes: b)!
    }

    /// True when the address is inside the prefix and the RFC 6052 reserved bits (u octet, suffix) are zero.
    public func matches(_ address: IPv6Address) -> Bool {
        let a = address.bytes
        let wholeBytes = length / 8
        for i in 0..<wholeBytes where a[i] != prefix.bytes[i] { return false }
        if a[8] != 0 { return false }
        let used = Set(embeddedOffsets)
        for i in wholeBytes..<16 where i != 8 && !used.contains(i) && a[i] != 0 { return false }
        return true
    }

    public func extract(from address: IPv6Address) -> IPv4Address? {
        guard matches(address) else { return nil }
        let a = address.bytes
        return IPv4Address(bytes: embeddedOffsets.map { a[$0] })
    }
}

public enum NAT64Discovery {
    /// RFC 7050 well-known IPv4-only names: the A records of `ipv4only.arpa`.
    public static let hostName = "ipv4only.arpa"
    public static let wellKnownIPv4: [IPv4Address] = [IPv4Address(192, 0, 0, 170), IPv4Address(192, 0, 0, 171)]

    /// Infers the NAT64 prefix from the AAAA answers for `ipv4only.arpa`.
    /// An answer pair that agrees on a prefix is preferred over a single match.
    public static func infer(fromAAAA answers: [IPv6Address]) -> NAT64Prefix? {
        var counts: [NAT64Prefix: Int] = [:]
        var order: [NAT64Prefix] = []
        for answer in answers {
            for length in [96, 64, 56, 48, 40, 32] {
                // The initializer clears everything past the prefix, which includes the embedded octets.
                guard let candidate = NAT64Prefix(answer, length: length),
                      let v4 = candidate.extract(from: answer), wellKnownIPv4.contains(v4) else { continue }
                if counts[candidate] == nil { order.append(candidate) }
                counts[candidate, default: 0] += 1
                break
            }
        }
        return order.max { counts[$0]! < counts[$1]! }
    }

    /// Same as `infer(fromAAAA:)` for resolver output held as text.
    public static func infer(fromAAAAText answers: [String]) -> NAT64Prefix? {
        infer(fromAAAA: answers.compactMap { IPv6Address(string: $0) })
    }
}
