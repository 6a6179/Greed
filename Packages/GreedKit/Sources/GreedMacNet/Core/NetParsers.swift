#if os(macOS)
import Foundation

public struct RouteEntry: Equatable, Sendable {
    public var destination: String
    public var gateway: String
    public var flags: String
    public var interface: String

    /// A default route that is not tied to an interface scope: the one the system actually uses.
    public var isUnscopedDefault: Bool { destination == "default" && !flags.contains("I") }
}

public struct DNSResolver: Equatable, Sendable {
    public var index: Int
    public var nameservers: [String] = []
    public var domain: String?
    public var flags = ""
    public var options = ""
    public var interface: String?

    /// The resolver that answers names no domain-specific resolver claims. Supplemental (split-DNS) and mDNS entries
    /// are not it.
    public var isDefault: Bool { domain == nil && !flags.contains("Supplemental") && !options.contains("mdns") }
}

/// Parsers for the read-only tools the helper and greedctl run. They only read what the tools print.
public enum NetParsers {
    /// Rows of `netstat -rn -f inet|inet6`: Destination Gateway Flags Netif [Expire].
    public static func parseNetstat(_ text: String) -> [RouteEntry] {
        var out: [RouteEntry] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let columns = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard columns.count >= 4, columns[0] != "Destination", columns[0] != "Routing", !columns[0].hasSuffix(":") else { continue }
            out.append(RouteEntry(destination: columns[0], gateway: columns[1], flags: columns[2], interface: columns[3]))
        }
        return out
    }

    /// Stops at the "scoped queries" section: it repeats the resolvers per interface.
    public static func parseDNSResolvers(_ text: String) -> [DNSResolver] {
        var resolvers: [DNSResolver] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("DNS configuration (for scoped queries)") { break }
            if line.hasPrefix("resolver #") {
                let number = Int(line.dropFirst("resolver #".count)) ?? resolvers.count + 1
                resolvers.append(DNSResolver(index: number))
                continue
            }
            guard !resolvers.isEmpty, let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            let last = resolvers.count - 1
            switch key {
            case let k where k.hasPrefix("nameserver["): resolvers[last].nameservers.append(value)
            case "domain": resolvers[last].domain = value
            case "flags": resolvers[last].flags = value
            case "options": resolvers[last].options = value
            case "if_index":
                if let open = value.firstIndex(of: "("), let close = value.firstIndex(of: ")"), open < close {
                    resolvers[last].interface = String(value[value.index(after: open)..<close])
                }
            default: break
            }
        }
        return resolvers
    }

    /// `interface: utun9` from `route -n get <address>`.
    public static func parseRouteGetInterface(_ text: String) -> String? {
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("interface:") {
                return trimmed.dropFirst("interface:".count).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// IPv4 and IPv6 addresses of an `ifconfig <if>` listing.
    public static func parseIfconfigAddresses(_ text: String) -> [String] {
        var out: [String] = []
        for line in text.split(separator: "\n") {
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard words.count >= 2, words[0] == "inet" || words[0] == "inet6" else { continue }
            out.append(words[1].split(separator: "%").first.map(String.init) ?? words[1])
        }
        return out
    }

    /// 100.64.0.0/10.
    public static func isCGNAT(_ address: String) -> Bool {
        let parts = address.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }
}
#endif
