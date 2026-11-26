#if os(macOS)
import Foundation
import SystemConfiguration

private final class WatchBox {
    let handler: @Sendable () -> Void
    init(_ handler: @escaping @Sendable () -> Void) { self.handler = handler }
}

/// The real dynamic store. `addTemporary` and `remove` only ever run in the root helper; the read calls are also used
/// by greedctl as an ordinary user.
public final class SCDynamicStoreBackend: DynamicStoring, @unchecked Sendable {
    private let store: SCDynamicStore
    private let name: String
    private let queue: DispatchQueue
    private var watchers: [SCDynamicStore] = []

    public init(name: String = "app.greed.helper", queue: DispatchQueue = DispatchQueue(label: "app.greed.dynamicstore")) throws {
        guard let store = SCDynamicStoreCreate(nil, name as CFString, nil, nil) else {
            throw BackendError("SCDynamicStoreCreate failed: \(Self.lastError())")
        }
        self.store = store
        self.name = name
        self.queue = queue
    }

    static func lastError() -> String { "\(String(cString: SCErrorString(SCError()))) (\(SCError()))" }

    public func keys(matching pattern: String) throws -> [String] {
        guard let list = SCDynamicStoreCopyKeyList(store, pattern as CFString) else { return [] }
        return (list as NSArray as? [String]) ?? []
    }

    public func value(forKey key: String) throws -> PlistValue? {
        guard let raw = SCDynamicStoreCopyValue(store, key as CFString) else { return nil }
        return PlistValue(foundation: raw)
    }

    public func addTemporary(key: String, value: PlistValue) throws {
        let object = value.foundation as AnyObject
        guard SCDynamicStoreAddTemporaryValue(store, key as CFString, object) else {
            throw BackendError("SCDynamicStoreAddTemporaryValue returned false for \(key): \(Self.lastError())")
        }
    }

    public func remove(key: String) throws {
        if SCDynamicStoreRemoveValue(store, key as CFString) { return }
        if SCError() == kSCStatusNoKey { return }
        throw BackendError("SCDynamicStoreRemoveValue failed for \(key): \(Self.lastError())")
    }

    public func watch(keys: [String], handler: @escaping @Sendable () -> Void) throws {
        let box = Unmanaged.passRetained(WatchBox(handler))
        var context = SCDynamicStoreContext(version: 0, info: box.toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: SCDynamicStoreCallBack = { _, _, info in
            guard let info else { return }
            Unmanaged<WatchBox>.fromOpaque(info).takeUnretainedValue().handler()
        }
        guard let watcher = SCDynamicStoreCreate(nil, "\(name).watch" as CFString, callback, &context) else {
            box.release()
            throw BackendError("SCDynamicStoreCreate (watch) failed: \(Self.lastError())")
        }
        guard SCDynamicStoreSetNotificationKeys(watcher, keys as CFArray, nil), SCDynamicStoreSetDispatchQueue(watcher, queue) else {
            box.release()
            throw BackendError("could not watch the dynamic store: \(Self.lastError())")
        }
        watchers.append(watcher)
    }
}
#endif
