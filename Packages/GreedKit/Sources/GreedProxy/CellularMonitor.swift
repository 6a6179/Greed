import Dispatch
import GreedProtocol
import Network
import Synchronization

public struct CellularPathSnapshot: Sendable, Equatable {
    public var status: CellularStatus
    /// The cellular interface, for `EgressPolicy.cellularInterface` and for scoping NAT64 discovery.
    public var interface: NWInterface?
    /// Kernel index of the cellular interface, which scopes NAT64 discovery. Kept apart from `interface` so tests can
    /// supply an index without a real `NWInterface`.
    public var interfaceIndex: UInt32?

    public init(status: CellularStatus, interface: NWInterface? = nil, interfaceIndex: UInt32? = nil) {
        self.status = status
        self.interface = interface
        self.interfaceIndex = interfaceIndex ?? interface.map { UInt32($0.index) }
    }

    public static let unknown = CellularPathSnapshot(status: .unknown)
}

/// Source of cellular path updates. `handler` is called on `queue`.
public protocol CellularPathSource: Sendable {
    func start(queue: DispatchSerialQueue, handler: @escaping @Sendable (CellularPathSnapshot) -> Void)
    func cancel()
}

/// Watches only the cellular interface, so `unsatisfiedReason` says whether Cellular Data is off for this app
/// (`cellularDenied`) rather than whatever the default route happens to be.
public final class NWCellularPathSource: CellularPathSource {
    private let monitor = Mutex<NWPathMonitor?>(nil)

    public init() {}

    public func start(queue: DispatchSerialQueue, handler: @escaping @Sendable (CellularPathSnapshot) -> Void) {
        // A cancelled NWPathMonitor cannot be restarted, so each start gets a fresh one.
        let fresh = NWPathMonitor(requiredInterfaceType: .cellular)
        fresh.pathUpdateHandler = { path in
            handler(Self.snapshot(of: path))
        }
        monitor.withLock { current in
            current?.cancel()
            current = fresh
        }
        fresh.start(queue: queue)
    }

    public func cancel() {
        monitor.withLock { current in
            current?.cancel()
            current = nil
        }
    }

    static func snapshot(of path: NWPath) -> CellularPathSnapshot {
        let status: CellularPathStatus = switch path.status {
        case .satisfied: .satisfied
        case .unsatisfied: .unsatisfied
        case .requiresConnection: .requiresConnection
        @unknown default: .unknown
        }
        let iface = path.availableInterfaces.first { $0.type == .cellular }
        let reason: String? = path.status == .satisfied ? nil : ConnectErrorMapper.text(for: path.unsatisfiedReason)
        return CellularPathSnapshot(
            status: CellularStatus(
                status: status, unsatisfiedReason: reason, interfaceName: iface?.name,
                supportsIPv4: path.supportsIPv4, supportsIPv6: path.supportsIPv6
            ),
            interface: iface
        )
    }
}
