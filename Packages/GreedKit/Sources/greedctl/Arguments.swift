import Foundation

/// Hand-rolled argument parsing: positionals, `--name value`, `--name=value` and bare `--flag`.
struct Arguments {
    private(set) var positionals: [String] = []
    private var values: [String: [String]] = [:]
    private var flags: Set<String> = []

    /// Options that take a value. Anything else starting with `--` is a flag.
    static let valueOptions: Set<String> = [
        "socket", "udid", "tcp", "phone-port", "forwarder-port", "proxy", "port", "map", "device", "url", "seconds", "warmup",
        "count", "connections", "bytes", "bulk-seconds", "interval", "out", "min-ok", "timeout", "targets", "lab", "cellular",
        "connect-delay", "drop-after", "connect-result", "duration", "phone-mbps", "strategies", "user-agent", "egress", "ipv4-literal", "bulk-url", "min-mbps", "concurrency",
        "phone-bytes", "phone-seconds",
        "helper-socket", "socks-port", "bypass", "manual", "store-dir", "save", "check", "cycle", "settle",
    ]

    struct UsageError: Error, CustomStringConvertible {
        var description: String
    }

    init(_ tokens: [String]) throws {
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            index += 1
            guard token.hasPrefix("--") else {
                positionals.append(token)
                continue
            }
            var name = String(token.dropFirst(2))
            if let equals = name.firstIndex(of: "=") {
                let value = String(name[name.index(after: equals)...])
                name = String(name[..<equals])
                values[name, default: []].append(value)
            } else if Self.valueOptions.contains(name) {
                guard index < tokens.count else { throw UsageError(description: "--\(name) needs a value") }
                values[name, default: []].append(tokens[index])
                index += 1
            } else {
                flags.insert(name)
            }
        }
    }

    func flag(_ name: String) -> Bool { flags.contains(name) }
    func value(_ name: String) -> String? { values[name]?.last }
    func all(_ name: String) -> [String] { values[name] ?? [] }

    func int(_ name: String) throws -> Int? {
        guard let text = value(name) else { return nil }
        guard let n = Int(text) else { throw UsageError(description: "--\(name) must be a whole number, got \(text)") }
        return n
    }

    func double(_ name: String) throws -> Double? {
        guard let text = value(name) else { return nil }
        guard let n = Double(text) else { throw UsageError(description: "--\(name) must be a number, got \(text)") }
        return n
    }

    func port(_ name: String) throws -> UInt16? {
        guard let n = try int(name) else { return nil }
        guard (0...65535).contains(n) else { throw UsageError(description: "--\(name) must be 0 to 65535") }
        return UInt16(n)
    }
}

/// `30`, `30s`, `10m`, `8h`.
func parseDuration(_ text: String) -> Double? {
    guard let last = text.last else { return nil }
    let scale: Double
    var number = text
    switch last {
    case "s": scale = 1; number.removeLast()
    case "m": scale = 60; number.removeLast()
    case "h": scale = 3600; number.removeLast()
    default: scale = 1
    }
    guard let n = Double(number), n >= 0 else { return nil }
    return n * scale
}
