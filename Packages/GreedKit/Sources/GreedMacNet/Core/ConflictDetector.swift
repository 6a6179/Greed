#if os(macOS)
import Foundation
import GreedHelperProtocol

/// Finds other software that owns the default route or the default resolver. Greed reports it by name where it can
/// and never pretends the tunnel works.
public final class ConflictDetector: @unchecked Sendable {
    private let commands: any CommandRunning
    private let store: any DynamicStoring

    public init(commands: any CommandRunning, store: any DynamicStoring) {
        self.commands = commands
        self.store = store
    }

    /// `ourInterface` is nil before the tunnel exists, or when the caller cannot know it (the Mac app). The resolver
    /// check only makes sense once it does. An interface that carries Greed's marker in the dynamic store is Greed's
    /// own and is never reported, so a nil `ourInterface` does not turn a running tunnel into a foreign VPN.
    public func detect(ourInterface: String?) -> [ConflictReport] {
        var conflicts: [ConflictReport] = []
        var seen = Set<String>()
        // Read only when a candidate exists, so the common case costs no store reads.
        var oursCache: Set<String>?
        func isGreeds(_ name: String) -> Bool {
            if oursCache == nil { oursCache = greedInterfaces() }
            return oursCache?.contains(name) == true
        }

        for family in ["inet", "inet6"] {
            guard let output = try? commands.run(CommandPolicy.netstat, ["-rn", "-f", family]), output.status == 0 else { continue }
            for route in NetParsers.parseNetstat(output.stdout) where route.isUnscopedDefault && route.interface.hasPrefix("utun") && route.interface != ourInterface && !isGreeds(route.interface) {
                guard seen.insert(route.interface).inserted else { continue }
                let culprit = culpritName(forInterface: route.interface)
                conflicts.append(ConflictReport(
                    kind: .foreignDefaultRoute, interface: route.interface, culprit: culprit,
                    detail: "\(culprit ?? "Another VPN") owns the default route on \(route.interface). Turn off its exit node or full-tunnel setting."))
            }
        }

        if let ourInterface, let output = try? commands.run(CommandPolicy.scutil, ["--dns"]), output.status == 0 {
            let first = NetParsers.parseDNSResolvers(output.stdout).first(where: \.isDefault)
            if first?.nameservers.first != TunnelAddressing.dnsV4 {
                let foreign = first?.interface.flatMap { $0 == ourInterface || isGreeds($0) ? nil : $0 }
                let culprit = foreign.flatMap { culpritName(forInterface: $0) }
                conflicts.append(ConflictReport(
                    kind: .foreignResolver, interface: foreign, culprit: culprit,
                    detail: "The first DNS resolver is \(first?.nameservers.first ?? "unknown"), not Greed's. \(culprit ?? "Another network setting") is overriding DNS."))
            }
        }
        return conflicts
    }

    /// The interfaces named by services that carry Greed's marker. The marker, not the address, decides: other tools
    /// use 198.18.0.1 too. A failed read gives an empty set, so a foreign VPN is never hidden by an error.
    private func greedInterfaces() -> Set<String> {
        guard let keys = try? store.keys(matching: DynamicStoreKeys.serviceKeyPattern) else { return [] }
        var names = Set<String>()
        for key in keys {
            guard let dict = (try? store.value(forKey: key))?.dictValue, dict[DynamicStoreKeys.markerField] != nil,
                let name = dict["InterfaceName"]?.stringValue
            else { continue }
            names.insert(name)
        }
        return names
    }

    /// Tailscale shows up as a utun carrying a 100.64/10 or fd7a:115c:a1e0:: address. Otherwise the user-visible
    /// service name from the dynamic store, if there is one.
    func culpritName(forInterface interface: String) -> String? {
        if let output = try? commands.run(CommandPolicy.ifconfig, [interface]), output.status == 0 {
            let addresses = NetParsers.parseIfconfigAddresses(output.stdout)
            if addresses.contains(where: { NetParsers.isCGNAT($0) || $0.lowercased().hasPrefix("fd7a:115c:a1e0:") }) {
                return "Tailscale"
            }
        }
        guard let keys = try? store.keys(matching: DynamicStoreKeys.serviceKeyPattern) else { return nil }
        for key in keys {
            guard let parts = DynamicStoreKeys.split(serviceKey: key), parts.proto == "IPv4",
                (try? store.value(forKey: key))?.dictValue?["InterfaceName"]?.stringValue == interface,
                let setup = try? store.value(forKey: "Setup:/Network/Service/\(parts.id)"),
                let name = setup.dictValue?["UserDefinedName"]?.stringValue
            else { continue }
            return name
        }
        return nil
    }
}
#endif
