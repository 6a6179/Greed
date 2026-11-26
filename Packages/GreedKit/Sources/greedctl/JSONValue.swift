import Foundation

/// Arbitrary JSON, for relaying bodies (the selftest) whose shape this tool does not own.
enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    static func parse(_ bytes: [UInt8]) -> JSONValue? {
        try? JSONDecoder().decode(JSONValue.self, from: Data(bytes))
    }

    /// Every leaf as `(dotted.path, value)`.
    func leaves(prefix: String = "") -> [(path: String, value: JSONValue)] {
        switch self {
        case .object(let o):
            return o.keys.sorted().flatMap { o[$0]!.leaves(prefix: prefix.isEmpty ? $0 : "\(prefix).\($0)") }
        case .array(let a):
            return a.enumerated().flatMap { $1.leaves(prefix: "\(prefix)[\($0)]") }
        default:
            return [(prefix, self)]
        }
    }

    var numberValue: Double? { if case .number(let n) = self { n } else { nil } }

    var text: String {
        switch self {
        case .null: "null"
        case .bool(let b): "\(b)"
        case .number(let n): n == n.rounded() && abs(n) < 1e15 ? String(Int(n)) : "\(n)"
        case .string(let s): s
        case .array, .object: ""
        }
    }

    /// Download speeds the phone's selftest reports, in Mbit/s, found by key name (`...Mbps` or `...BytesPerSecond`).
    func reportedMbps() -> [(path: String, mbps: Double)] {
        leaves().compactMap { leaf in
            guard let n = leaf.value.numberValue else { return nil }
            let key = leaf.path.lowercased()
            if key.contains("mbps") || key.contains("mbit") { return (leaf.path, n) }
            if key.contains("bytespersecond") { return (leaf.path, n * 8 / 1_000_000) }
            return nil
        }
    }
}
