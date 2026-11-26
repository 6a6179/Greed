#if os(macOS)
import Foundation

/// A read-only picture of the network configuration, for verify-clean: capture before, capture after, diff. It never
/// writes anything.
public struct NetSnapshot: Equatable, Sendable {
    public var proxy: String
    public var dns: String
    public var routes: [String]
    public var greedKeys: [String]

    public init(proxy: String, dns: String, routes: [String], greedKeys: [String]) {
        self.proxy = proxy
        self.dns = dns
        self.routes = routes
        self.greedKeys = greedKeys
    }

    public static func capture(commands: any CommandRunning, store: any DynamicStoring) throws -> NetSnapshot {
        let proxy = try commands.run(CommandPolicy.scutil, ["--proxy"]).stdout
        let dns = try commands.run(CommandPolicy.scutil, ["--dns"]).stdout
        var routes: [String] = []
        for family in ["inet", "inet6"] {
            let output = try commands.run(CommandPolicy.netstat, ["-rn", "-f", family])
            for entry in NetParsers.parseNetstat(output.stdout) where !entry.flags.contains("W") && !entry.flags.contains("L") {
                routes.append("\(family) \(entry.destination) \(entry.gateway) \(entry.flags) \(entry.interface)")
            }
        }
        var keys: [String] = []
        for key in try store.keys(matching: DynamicStoreKeys.serviceKeyPattern) {
            if try store.value(forKey: key)?.dictValue?[DynamicStoreKeys.markerField] != nil { keys.append(key) }
        }
        return NetSnapshot(proxy: normalize(proxy), dns: normalize(dns, dropping: ["reach"]), routes: routes.sorted(), greedKeys: keys.sorted())
    }

    private static func normalize(_ text: String, dropping prefixes: [String] = []) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { line in !prefixes.contains { line.hasPrefix($0) } }
            .joined(separator: "\n")
    }

    /// Human-readable differences. Empty means the network looks the way it did.
    public static func diff(before: NetSnapshot, after: NetSnapshot) -> [String] {
        var out: [String] = []
        if before.proxy != after.proxy { out.append("system proxy settings changed") }
        if before.dns != after.dns { out.append("DNS resolver configuration changed") }
        let beforeRoutes = Set(before.routes), afterRoutes = Set(after.routes)
        for route in afterRoutes.subtracting(beforeRoutes).sorted() { out.append("route added: \(route)") }
        for route in beforeRoutes.subtracting(afterRoutes).sorted() { out.append("route removed: \(route)") }
        for key in Set(after.greedKeys).subtracting(before.greedKeys).sorted() { out.append("Greed dynamic-store key present: \(key)") }
        return out
    }
}
#endif
