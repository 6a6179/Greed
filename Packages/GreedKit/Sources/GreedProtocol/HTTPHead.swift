public struct HTTPHeader: Sendable, Hashable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

public enum HTTPParseError: Error, Sendable, Equatable {
    case malformedRequestLine
    case malformedHeader
    /// A header line starting with space or tab (RFC 7230 obs-fold) or a bare LF.
    case obsoleteLineFolding
    case bareLineFeed
    case tooManyHeaders
    case headTooLarge
    case unsupportedVersion

    /// Status line to answer with.
    public var statusCode: Int {
        switch self {
        case .tooManyHeaders, .headTooLarge: 431
        default: 400
        }
    }
}

/// A parsed request head. `byteCount` is the length of the head including the terminating blank line,
/// so the bytes after it belong to the body.
public struct HTTPHead: Sendable, Equatable {
    public var method: String
    public var target: String
    /// 0 or 1 (the minor version of HTTP/1.x).
    public var minorVersion: Int
    public var headers: [HTTPHeader]
    public var byteCount: Int

    public func firstValue(of name: String) -> String? {
        headers.first { $0.name.caseInsensitiveEquals(name) }?.value
    }

    public func values(of name: String) -> [String] {
        headers.filter { $0.name.caseInsensitiveEquals(name) }.map(\.value)
    }

    public func hasHeader(named name: String) -> Bool {
        headers.contains { $0.name.caseInsensitiveEquals(name) }
    }
}

public enum HTTPHeadParser {
    public enum Outcome: Sendable, Equatable {
        case incomplete
        case complete(HTTPHead)
        case invalid(HTTPParseError)
    }

    /// Parses a request head from the accumulated prefix of a stream. Strict: CRLF only, no folded headers,
    /// header names are tokens, values contain no control characters, at most `maxHeaders` headers,
    /// at most `maxBytes` in the head.
    public static func parse(
        _ buffer: [UInt8],
        maxBytes: Int = Wire.Limits.handshakeBufferCap,
        maxHeaders: Int = Wire.Limits.maxHeaderCount
    ) -> Outcome {
        let end: Int
        switch scan(buffer, from: 0) {
        case .bareLineFeed: return .invalid(.bareLineFeed)
        case .notFound: return buffer.count >= maxBytes ? .invalid(.headTooLarge) : .incomplete
        case .found(let e): end = e
        }
        if end > maxBytes { return .invalid(.headTooLarge) }

        var lines: [ArraySlice<UInt8>] = []
        var start = 0
        var j = 0
        while j < end - 2 {  // stop before the final CRLF of the blank line
            if buffer[j] == 0x0D && buffer[j + 1] == 0x0A {
                lines.append(buffer[start..<j])
                start = j + 2
                j += 2
            } else {
                j += 1
            }
        }
        guard let requestLine = lines.first, !requestLine.isEmpty else { return .invalid(.malformedRequestLine) }

        let parts = requestLine.split(separator: 0x20, omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty else { return .invalid(.malformedRequestLine) }
        guard parts[0].allSatisfy({ isTokenByte($0) }), parts[0].count <= 32 else { return .invalid(.malformedRequestLine) }
        guard parts[1].allSatisfy({ $0 > 0x20 && $0 != 0x7f }), parts[1].count <= Wire.Limits.maxRequestLineLength else {
            return .invalid(.malformedRequestLine)
        }
        let version = Array(parts[2])
        let minor: Int
        if version == Array("HTTP/1.1".utf8) {
            minor = 1
        } else if version == Array("HTTP/1.0".utf8) {
            minor = 0
        } else if version.starts(with: Array("HTTP/".utf8)) {
            return .invalid(.unsupportedVersion)
        } else {
            return .invalid(.malformedRequestLine)
        }
        guard let method = String(validating: parts[0], as: UTF8.self),
              let target = String(validating: parts[1], as: UTF8.self) else { return .invalid(.malformedRequestLine) }

        var headers: [HTTPHeader] = []
        for line in lines.dropFirst() {
            guard let first = line.first else { return .invalid(.malformedHeader) }
            if first == 0x20 || first == 0x09 { return .invalid(.obsoleteLineFolding) }
            guard let colon = line.firstIndex(of: UInt8(ascii: ":")), colon > line.startIndex else {
                return .invalid(.malformedHeader)
            }
            let nameBytes = line[line.startIndex..<colon]
            guard nameBytes.allSatisfy({ isTokenByte($0) }) else { return .invalid(.malformedHeader) }
            var valueBytes = line[line.index(after: colon)...]
            while let f = valueBytes.first, f == 0x20 || f == 0x09 { valueBytes = valueBytes.dropFirst() }
            while let l = valueBytes.last, l == 0x20 || l == 0x09 { valueBytes = valueBytes.dropLast() }
            guard valueBytes.allSatisfy({ ($0 >= 0x20 && $0 != 0x7f) || $0 == 0x09 }) else { return .invalid(.malformedHeader) }
            guard let name = String(validating: nameBytes, as: UTF8.self),
                  let value = String(validating: valueBytes, as: UTF8.self) else { return .invalid(.malformedHeader) }
            headers.append(HTTPHeader(name: name, value: value))
            if headers.count > maxHeaders { return .invalid(.tooManyHeaders) }
        }

        return .complete(HTTPHead(method: method, target: target, minorVersion: minor, headers: headers, byteCount: end))
    }

    enum Scan: Equatable {
        case notFound(resumeAt: Int)
        case found(end: Int)
        case bareLineFeed
    }

    /// Looks for the blank line that ends a head, starting at `start` (callers resuming a scan pass the previous
    /// `resumeAt`). A line feed without a carriage return is reported at once instead of waiting for a terminator
    /// that may never come.
    static func scan(_ buffer: [UInt8], from start: Int) -> Scan {
        var i = start
        let n = buffer.count
        while i < n {
            if buffer[i] == 0x0A {
                if i == 0 || buffer[i - 1] != 0x0D { return .bareLineFeed }
                if i >= 3 && buffer[i - 2] == 0x0A && buffer[i - 3] == 0x0D { return .found(end: i + 1) }
            }
            i += 1
        }
        return .notFound(resumeAt: max(0, n - 3))
    }

    static func isTokenByte(_ b: UInt8) -> Bool {
        switch b {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: true
        case UInt8(ascii: "!"), UInt8(ascii: "#"), UInt8(ascii: "$"), UInt8(ascii: "%"), UInt8(ascii: "&"),
             UInt8(ascii: "'"), UInt8(ascii: "*"), UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "."),
             UInt8(ascii: "^"), UInt8(ascii: "_"), UInt8(ascii: "`"), UInt8(ascii: "|"), UInt8(ascii: "~"): true
        default: false
        }
    }
}

extension String {
    /// ASCII case-insensitive equality without Foundation.
    func caseInsensitiveEquals(_ other: String) -> Bool {
        let a = self.utf8, b = other.utf8
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) where lowerASCII(x) != lowerASCII(y) { return false }
        return true
    }
}

@inline(__always)
func lowerASCII(_ b: UInt8) -> UInt8 { (b >= 0x41 && b <= 0x5A) ? b | 0x20 : b }
