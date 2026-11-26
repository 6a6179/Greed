#if os(macOS)
import Foundation

/// The proxy settings Greed writes and how a service's current value is judged against the journal.
public enum ProxyTemplate {
    public static let defaultExceptions = [
        "localhost", "127.0.0.0/8", "::1", "*.local", "169.254.0.0/16", "fe80::/10", "10.0.0.0/8", "172.16.0.0/12",
        "192.168.0.0/16", "100.64.0.0/10", "*.ts.net",
    ]

    /// Every key Greed sets. Restore only reasons about these.
    public static let ownedKeys: [String] = [
        "HTTPEnable", "HTTPProxy", "HTTPPort", "HTTPSEnable", "HTTPSProxy", "HTTPSPort", "SOCKSEnable", "SOCKSProxy",
        "SOCKSPort", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable", "ExcludeSimpleHostnames", "ExceptionsList",
    ]

    /// The original dictionary with Greed's keys merged over it. The proxy host is always 127.0.0.1.
    public static func applied(over original: [String: PlistValue]?, socksPort: UInt16, extraBypass: [String]) -> [String: PlistValue] {
        var merged = original ?? [:]
        let port = PlistValue.int(Int(socksPort))
        let host = PlistValue.string("127.0.0.1")
        merged["HTTPEnable"] = .int(1)
        merged["HTTPProxy"] = host
        merged["HTTPPort"] = port
        merged["HTTPSEnable"] = .int(1)
        merged["HTTPSProxy"] = host
        merged["HTTPSPort"] = port
        merged["SOCKSEnable"] = .int(1)
        merged["SOCKSProxy"] = host
        merged["SOCKSPort"] = port
        merged["ProxyAutoConfigEnable"] = .int(0)
        merged["ProxyAutoDiscoveryEnable"] = .int(0)
        merged["ExcludeSimpleHostnames"] = .int(1)
        var exceptions: [String] = []
        for entry in defaultExceptions + extraBypass where !exceptions.contains(entry) { exceptions.append(entry) }
        merged["ExceptionsList"] = .array(exceptions.map { .string($0) })
        return merged
    }

    public enum RestoreDecision: Equatable, Sendable {
        /// The live value is exactly what Greed wrote: put the original back.
        case unchanged
        /// Greed's keys are intact but something else in the dictionary changed: put back only Greed's keys.
        case onlyOtherKeysChanged
        /// The live value already equals the original: nothing to write.
        case alreadyOriginal
        /// The user changed a key Greed owns: leave the service alone and say so.
        case userEdited
    }

    public static func decide(current: [String: PlistValue]?, entry: JournalEntry) -> RestoreDecision {
        if current == entry.applied { return .unchanged }
        if current == entry.original { return .alreadyOriginal }
        if let current, ownedKeys.allSatisfy({ current[$0] == entry.applied[$0] }) { return .onlyOtherKeysChanged }
        return .userEdited
    }

    /// The value to write for a decision that needs a write.
    public static func restoredValue(current: [String: PlistValue]?, entry: JournalEntry, decision: RestoreDecision) -> [String: PlistValue]? {
        switch decision {
        case .unchanged:
            return entry.original
        case .onlyOtherKeysChanged:
            var value = current ?? [:]
            for key in ownedKeys {
                if let originalValue = entry.original?[key] { value[key] = originalValue } else { value[key] = nil }
            }
            return value
        case .alreadyOriginal, .userEdited:
            return current
        }
    }

    private static let vpnTypes: Set<String> = ["PPP", "L2TP", "IPSec", "VPN", "PPTP"]

    public static func isVPNInterfaceType(_ type: String?) -> Bool {
        guard let type else { return false }
        return vpnTypes.contains(type)
    }

    /// Enabled, with a BSD device, and not a VPN or PPP service.
    public static func eligible(_ services: [ServiceInfo]) -> [ServiceInfo] {
        services.filter { $0.enabled && $0.bsdDevice != nil && !isVPNInterfaceType($0.interfaceType) }
    }
}
#endif
