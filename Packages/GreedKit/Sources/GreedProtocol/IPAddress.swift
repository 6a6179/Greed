/// Dotted-quad IPv4 address held as a host-order integer.
public struct IPv4Address: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let value: UInt32

    public init(_ value: UInt32) { self.value = value }

    public init(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) {
        self.value = UInt32(a) << 24 | UInt32(b) << 16 | UInt32(c) << 8 | UInt32(d)
    }

    public init?(bytes: some Collection<UInt8>) {
        guard bytes.count == 4 else { return nil }
        var v: UInt32 = 0
        for b in bytes { v = v << 8 | UInt32(b) }
        self.value = v
    }

    /// Strict dotted-quad: exactly four decimal fields of 1-3 digits, no leading zeros, each at most 255.
    /// Forms only `inet_aton` accepts (hex, octal, short, single integer) are deliberately not parsed here.
    public init?(string: String) {
        let fields = string.utf8.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        guard fields.count == 4 else { return nil }
        var v: UInt32 = 0
        for field in fields {
            guard (1...3).contains(field.count) else { return nil }
            if field.count > 1 && field.first == UInt8(ascii: "0") { return nil }
            var n: UInt32 = 0
            for c in field {
                guard c >= 0x30 && c <= 0x39 else { return nil }
                n = n * 10 + UInt32(c - 0x30)
            }
            guard n <= 255 else { return nil }
            v = v << 8 | n
        }
        self.value = v
    }

    public var bytes: [UInt8] {
        [UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
         UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
    }

    public var description: String {
        let b = bytes
        return "\(b[0]).\(b[1]).\(b[2]).\(b[3])"
    }

    public static func < (l: IPv4Address, r: IPv4Address) -> Bool { l.value < r.value }

    public func isInside(_ network: IPv4Address, prefix: Int) -> Bool {
        guard (0...32).contains(prefix) else { return false }
        if prefix == 0 { return true }
        let mask: UInt32 = prefix == 32 ? .max : ~(UInt32.max >> UInt32(prefix))
        return (value & mask) == (network.value & mask)
    }
}

/// IPv6 address as sixteen bytes in network order. Zone identifiers are not part of the value.
public struct IPv6Address: Sendable, Hashable, CustomStringConvertible {
    public let bytes: [UInt8]

    public init?(bytes: some Collection<UInt8>) {
        guard bytes.count == 16 else { return nil }
        self.bytes = Array(bytes)
    }

    public static let unspecified = IPv6Address(bytes: [UInt8](repeating: 0, count: 16))!
    public static let loopback = IPv6Address(bytes: [UInt8](repeating: 0, count: 15) + [1])!

    /// Parses RFC 4291 text forms, including `::` compression and an embedded dotted-quad tail.
    /// A `%zone` suffix is accepted only when `allowZone` is set and is discarded.
    public init?(string: String, allowZone: Bool = false) {
        var text = Substring(string)
        if let pct = text.firstIndex(of: "%") {
            guard allowZone, text.index(after: pct) != text.endIndex else { return nil }
            text = text[..<pct]
        }
        let utf8 = Array(text.utf8)
        guard !utf8.isEmpty, utf8.count <= 45, utf8.allSatisfy({ $0 < 0x80 }) else { return nil }

        var compressionAt: Int?
        var i = 0
        while i + 1 < utf8.count {
            if utf8[i] == UInt8(ascii: ":") && utf8[i + 1] == UInt8(ascii: ":") {
                guard compressionAt == nil else { return nil }
                compressionAt = i
                i += 2
                // ":::" is never valid
                if i < utf8.count && utf8[i] == UInt8(ascii: ":") { return nil }
            } else {
                i += 1
            }
        }

        let leftText: Substring
        let rightText: Substring?
        if let at = compressionAt {
            let idx = text.utf8.index(text.utf8.startIndex, offsetBy: at)
            let after = text.utf8.index(idx, offsetBy: 2)
            leftText = text[..<idx]
            rightText = text[after...]
        } else {
            leftText = text
            rightText = nil
        }

        func groups(_ part: Substring, mayEndWithIPv4: Bool) -> [UInt16]? {
            if part.isEmpty { return [] }
            let pieces = part.split(separator: ":", omittingEmptySubsequences: false)
            var out: [UInt16] = []
            for (n, piece) in pieces.enumerated() {
                if piece.contains(".") {
                    guard mayEndWithIPv4, n == pieces.count - 1, let v4 = IPv4Address(string: String(piece)) else { return nil }
                    out.append(UInt16(truncatingIfNeeded: v4.value >> 16))
                    out.append(UInt16(truncatingIfNeeded: v4.value))
                    continue
                }
                guard (1...4).contains(piece.utf8.count),
                      piece.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || (($0 | 0x20) >= 0x61 && ($0 | 0x20) <= 0x66) }),
                      let g = UInt16(piece, radix: 16)
                else { return nil }
                out.append(g)
            }
            return out
        }

        let left: [UInt16]
        let right: [UInt16]
        if let rightText {
            guard let l = groups(leftText, mayEndWithIPv4: false), let r = groups(rightText, mayEndWithIPv4: true),
                  l.count + r.count <= 7 else { return nil }
            left = l
            right = r
        } else {
            guard let l = groups(leftText, mayEndWithIPv4: true), l.count == 8 else { return nil }
            left = l
            right = []
        }

        let all = left + [UInt16](repeating: 0, count: 8 - left.count - right.count) + right
        var out: [UInt8] = []
        out.reserveCapacity(16)
        for g in all { out.append(UInt8(g >> 8)); out.append(UInt8(g & 0xff)) }
        self.bytes = out
    }

    public var groups: [UInt16] {
        (0..<8).map { UInt16(bytes[$0 * 2]) << 8 | UInt16(bytes[$0 * 2 + 1]) }
    }

    /// RFC 5952 text: lower-case, longest run of two or more zero groups compressed.
    public var description: String {
        let g = groups
        var bestStart = -1, bestLen = 0
        var i = 0
        while i < 8 {
            if g[i] == 0 {
                var j = i
                while j < 8 && g[j] == 0 { j += 1 }
                if j - i > bestLen { bestStart = i; bestLen = j - i }
                i = j
            } else { i += 1 }
        }
        if bestLen < 2 { bestStart = -1 }
        var out = ""
        var k = 0
        while k < 8 {
            if k == bestStart {
                out += k == 0 ? "::" : ":"
                k += bestLen
                continue
            }
            out += String(g[k], radix: 16)
            if k != 7 { out += ":" }
            k += 1
        }
        return out
    }
}

public enum IPAddress: Sendable, Hashable, CustomStringConvertible {
    case v4(IPv4Address)
    case v6(IPv6Address)

    public init?(string: String, allowZone: Bool = false) {
        if let v4 = IPv4Address(string: string) {
            self = .v4(v4)
        } else if let v6 = IPv6Address(string: string, allowZone: allowZone) {
            self = .v6(v6)
        } else {
            return nil
        }
    }

    public init?(bytes: some Collection<UInt8>) {
        switch bytes.count {
        case 4: self = .v4(IPv4Address(bytes: bytes)!)
        case 16: self = .v6(IPv6Address(bytes: bytes)!)
        default: return nil
        }
    }

    public var bytes: [UInt8] {
        switch self {
        case .v4(let a): a.bytes
        case .v6(let a): a.bytes
        }
    }

    public var isIPv4: Bool { if case .v4 = self { true } else { false } }

    public var description: String {
        switch self {
        case .v4(let a): a.description
        case .v6(let a): a.description
        }
    }
}
