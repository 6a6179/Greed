#if os(macOS)
import Foundation
import SystemConfiguration

public final class SCPreferencesBackend: ProxyPreferencesOpening {
    private let name: String
    public init(name: String = "app.greed.helper") { self.name = name }

    public func open() throws -> any ProxyPreferencesSession {
        guard let prefs = SCPreferencesCreate(nil, name as CFString, nil) else {
            throw BackendError("SCPreferencesCreate failed: \(SCDynamicStoreBackend.lastError())")
        }
        return SCPreferencesSessionImpl(prefs: prefs)
    }
}

final class SCPreferencesSessionImpl: ProxyPreferencesSession {
    private let prefs: SCPreferences
    private var locked = false

    init(prefs: SCPreferences) { self.prefs = prefs }

    private func fail(_ what: String) -> BackendError { BackendError("\(what): \(SCDynamicStoreBackend.lastError())") }

    /// Another process (System Settings, `networksetup`) may hold the lock. Waiting forever would freeze the helper's only
    /// queue, which also serves EOF, ping timeouts and SIGTERM, so this tries for about two seconds and then fails. The
    /// journal stays, and the restore retry takes over.
    func lock() throws {
        let attempts = 10
        for attempt in 1...attempts {
            if SCPreferencesLock(prefs, false) {
                locked = true
                return
            }
            guard SCError() == Int32(kSCStatusPrefsBusy), attempt < attempts else { break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        throw fail("SCPreferencesLock")
    }

    func unlock() {
        guard locked else { return }
        locked = false
        SCPreferencesUnlock(prefs)
    }

    func services() throws -> [ServiceInfo] {
        guard let set = SCNetworkSetCopyCurrent(prefs) else { throw fail("SCNetworkSetCopyCurrent") }
        guard let list = SCNetworkSetCopyServices(set) as NSArray? as? [SCNetworkService] else { return [] }
        return list.compactMap { service in
            guard let id = SCNetworkServiceGetServiceID(service) as String? else { return nil }
            let interface = SCNetworkServiceGetInterface(service)
            return ServiceInfo(
                id: id,
                name: (SCNetworkServiceGetName(service) as String?) ?? id,
                enabled: SCNetworkServiceGetEnabled(service),
                bsdDevice: interface.flatMap { SCNetworkInterfaceGetBSDName($0) as String? },
                interfaceType: interface.flatMap { SCNetworkInterfaceGetInterfaceType($0) as String? })
        }
    }

    func serviceExists(_ serviceID: String) throws -> Bool {
        SCNetworkServiceCopy(prefs, serviceID as CFString) != nil
    }

    private func proxiesProtocol(of serviceID: String, create: Bool) throws -> SCNetworkProtocol? {
        guard let service = SCNetworkServiceCopy(prefs, serviceID as CFString) else { throw fail("SCNetworkServiceCopy(\(serviceID))") }
        if let existing = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) { return existing }
        guard create else { return nil }
        guard SCNetworkServiceAddProtocolType(service, kSCNetworkProtocolTypeProxies) else { throw fail("SCNetworkServiceAddProtocolType") }
        return SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies)
    }

    func proxies(of serviceID: String) throws -> [String: PlistValue]? {
        guard let proto = try proxiesProtocol(of: serviceID, create: false),
            let configuration = SCNetworkProtocolGetConfiguration(proto) as NSDictionary? as? [String: Any]
        else { return nil }
        return PlistValue(foundation: configuration)?.dictValue
    }

    func setProxies(_ value: [String: PlistValue]?, of serviceID: String) throws {
        guard let proto = try proxiesProtocol(of: serviceID, create: value != nil) else { return }
        let configuration = value.map { PlistValue.dict($0).foundation as? [String: Any] ?? [:] as [String: Any] }
        guard SCNetworkProtocolSetConfiguration(proto, configuration.map { $0 as CFDictionary }) else {
            throw fail("SCNetworkProtocolSetConfiguration(\(serviceID))")
        }
    }

    func commit() throws {
        guard SCPreferencesCommitChanges(prefs) else { throw fail("SCPreferencesCommitChanges") }
    }

    func apply() throws {
        guard SCPreferencesApplyChanges(prefs) else { throw fail("SCPreferencesApplyChanges") }
    }
}
#endif
