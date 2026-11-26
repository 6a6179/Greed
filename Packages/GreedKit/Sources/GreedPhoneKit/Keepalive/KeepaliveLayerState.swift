import GreedProtocol

/// What one keepalive layer is doing, in terms the UI and the status API both understand.
public enum KeepaliveLayerState: Sendable, Equatable {
    case off
    case starting
    case active
    /// The system took the layer away (audio interruption, location session not in use). It is being re-armed.
    case interrupted(String)
    /// The layer cannot run here: a background mode is missing, permission is denied, smoke mode.
    case unavailable(String)
    /// The layer tried to start and the system refused.
    case failed(String)

    public var isActive: Bool { self == .active }

    public var reason: String? {
        switch self {
        case .interrupted(let r), .unavailable(let r), .failed(let r): r
        case .off, .starting, .active: nil
        }
    }

    public func status(enabled: Bool, interruptions: Int) -> KeepaliveLayerStatus {
        let phase: KeepaliveLayerPhase = switch self {
        case .off: .off
        case .starting: .starting
        case .active: .running
        case .interrupted: .interrupted
        case .unavailable: .unavailable
        case .failed: .failed
        }
        return KeepaliveLayerStatus(enabled: enabled, phase: phase, detail: reason, interruptions: interruptions)
    }
}
