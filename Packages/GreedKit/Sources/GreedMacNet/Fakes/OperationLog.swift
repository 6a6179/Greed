#if os(macOS)
import Foundation

/// An ordered record of everything the fakes were asked to do. Tests assert on it; the dry-run daemon streams it to
/// stderr so an end-to-end test can read it.
public final class OperationLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    private let sink: (@Sendable (String) -> Void)?

    public init(sink: (@Sendable (String) -> Void)? = nil) {
        self.sink = sink
    }

    public func record(_ operation: String) {
        lock.lock()
        items.append(operation)
        lock.unlock()
        sink?(operation)
    }

    public var entries: [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    public func clear() {
        lock.lock()
        items.removeAll()
        lock.unlock()
    }

    /// Operations that change something, in order: drops the reads (`store.get`, `store.keys`, `prefs.proxies`, ...).
    public var mutations: [String] {
        entries.filter { entry in
            !["store.get", "store.keys", "prefs.proxies", "prefs.services", "journal.load", "port.check", "dns.probe", "prefs.open"].contains { entry.hasPrefix($0) }
                && !(entry.hasPrefix("cmd ") && Self.isReadOnlyCommand(entry))
        }
    }

    private static func isReadOnlyCommand(_ entry: String) -> Bool {
        entry.hasPrefix("cmd /usr/sbin/netstat") || entry.hasPrefix("cmd /usr/sbin/scutil") || entry.hasPrefix("cmd /sbin/route -n get")
            || (entry.hasPrefix("cmd /sbin/ifconfig utun") && entry.split(separator: " ").count == 3)
    }
}

/// Small helper so each fake guards its own state without repeating the lock dance.
final class Guarded<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func with<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}
#endif
