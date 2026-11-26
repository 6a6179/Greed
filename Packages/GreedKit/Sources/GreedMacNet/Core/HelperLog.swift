#if os(macOS)
public typealias HelperLog = @Sendable (String) -> Void

/// Identity of this helper process: stamped on every key it writes so a later sweep can tell live from dead.
public struct HelperIdentity: Sendable {
    public var bootID: String
    public var pid: Int32
    public var makeServiceID: @Sendable () -> String

    public init(bootID: String, pid: Int32, makeServiceID: @escaping @Sendable () -> String) {
        self.bootID = bootID
        self.pid = pid
        self.makeServiceID = makeServiceID
    }

    public var marker: String { "\(bootID):\(pid)" }
}

public enum DynamicStoreKeys {
    public static let serviceKeyPattern = "State:/Network/Service/[^/]+/(IPv4|IPv6|DNS)"
    public static let globalIPv4 = "State:/Network/Global/IPv4"
    public static let globalDNS = "State:/Network/Global/DNS"
    public static let markerField = "GreedSession"

    public static func serviceKey(_ serviceID: String, _ protocolName: String) -> String {
        "State:/Network/Service/\(serviceID)/\(protocolName)"
    }

    /// `(serviceID, protocol)` of a `State:/Network/Service/<id>/<proto>` key.
    public static func split(serviceKey key: String) -> (id: String, proto: String)? {
        let prefix = "State:/Network/Service/"
        guard key.hasPrefix(prefix) else { return nil }
        let parts = key.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty else { return nil }
        return (String(parts[0]), String(parts[1]))
    }
}
#endif
