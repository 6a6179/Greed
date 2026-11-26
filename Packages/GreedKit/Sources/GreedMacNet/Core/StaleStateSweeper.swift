#if os(macOS)
import Foundation

/// Removes dynamic-store service entries that Greed wrote and nobody owns any more. A temporary key only vanishes with
/// its session if no other session rewrote it, so a crash can leave an `OverridePrimary` service pointing at a dead
/// interface and the Mac offline. Keys without the Greed marker are never touched.
public final class StaleStateSweeper: @unchecked Sendable {
    private let store: any DynamicStoring
    private let interfaces: any InterfaceChecking
    private let processes: any ProcessLiveness
    private let identity: HelperIdentity
    private let log: HelperLog

    public init(store: any DynamicStoring, interfaces: any InterfaceChecking, processes: any ProcessLiveness, identity: HelperIdentity, log: @escaping HelperLog) {
        self.store = store
        self.interfaces = interfaces
        self.processes = processes
        self.identity = identity
        self.log = log
    }

    public struct Marker: Equatable, Sendable {
        public var bootID: String
        public var pid: Int32

        public init?(_ text: String) {
            guard let colon = text.lastIndex(of: ":"), let pid = Int32(text[text.index(after: colon)...]), pid > 0 else { return nil }
            bootID = String(text[..<colon])
            self.pid = pid
        }
    }

    /// Returns the keys it removed. `activeServiceID` is the tunnel this helper is running right now, if any.
    @discardableResult
    public func sweep(activeServiceID: String?) throws -> [String] {
        var groups: [String: [(key: String, dict: [String: PlistValue])]] = [:]
        for key in try store.keys(matching: DynamicStoreKeys.serviceKeyPattern) {
            guard let parts = DynamicStoreKeys.split(serviceKey: key), let dict = try store.value(forKey: key)?.dictValue,
                dict[DynamicStoreKeys.markerField]?.stringValue != nil
            else { continue }
            groups[parts.id, default: []].append((key, dict))
        }

        var removed: [String] = []
        for (serviceID, members) in groups.sorted(by: { $0.key < $1.key }) {
            guard let reason = staleReason(serviceID: serviceID, members: members.map(\.dict), activeServiceID: activeServiceID) else { continue }
            for member in members.sorted(by: { $0.key < $1.key }) {
                try store.remove(key: member.key)
                removed.append(member.key)
            }
            log("swept stale Greed service \(serviceID): \(reason)")
        }
        return removed
    }

    func staleReason(serviceID: String, members: [[String: PlistValue]], activeServiceID: String?) -> String? {
        for dict in members {
            if let name = dict["InterfaceName"]?.stringValue, !interfaces.exists(name) {
                return "interface \(name) is gone"
            }
        }
        guard let text = members.compactMap({ $0[DynamicStoreKeys.markerField]?.stringValue }).first, let marker = Marker(text) else {
            return "marker is unreadable"
        }
        if marker.pid == identity.pid {
            if marker.bootID != identity.bootID { return "written by an earlier helper that had this pid" }
            return serviceID == activeServiceID ? nil : "this helper no longer runs that tunnel"
        }
        return processes.isAlive(pid: marker.pid) ? nil : "session pid \(marker.pid) is dead"
    }
}
#endif
