#if os(iOS)
import Foundation
import GreedProtocol
import Observation

/// One facade over the three keepalive layers. It decides what may run (smoke mode, `InfoPlistAudit`), applies a
/// `KeepaliveConfig`, and reports one `KeepaliveStatus` for the UI and the status API. Nothing here traps when a
/// background mode is missing or a permission is denied: the layer is marked unavailable and the others carry on.
@MainActor @Observable
public final class KeepaliveCoordinator {
    public let audio = AudioKeepalive()
    public let location = LocationKeepalive()
    public let awake = KeepAwake()
    public let audit: InfoPlistAudit
    public let isSmoke: Bool
    public private(set) var config: KeepaliveConfig = .allOff
    public private(set) var isRunning = false
    @ObservationIgnored public var onChange: (() -> Void)?
    @ObservationIgnored private var foreground = true

    public init(audit: InfoPlistAudit = .read(), smoke: Bool = false) {
        self.audit = audit
        self.isSmoke = smoke
        let notify: () -> Void = { [weak self] in self?.onChange?() }
        audio.onChange = notify
        location.onChange = notify
        awake.onChange = notify
    }

    public var status: KeepaliveStatus {
        if isSmoke { return KeepaliveStatus() }
        return KeepaliveStatus(
            foregroundHold: awake.state.status(enabled: config.foregroundHold || config.stayAwakeWhileCharging, interruptions: 0),
            silentAudio: audio.state.status(enabled: config.silentAudio, interruptions: audio.interruptionCount),
            location: location.state.status(enabled: config.location, interruptions: location.interruptionCount)
        )
    }

    /// Starts the enabled layers. Call from the Start tap while the app is in the foreground: location authorization
    /// and a new background activity session both need that.
    public func start(_ config: KeepaliveConfig, isForeground: Bool = true) {
        self.config = isSmoke ? .allOff : config
        foreground = isForeground
        isRunning = true
        apply()
    }

    /// Applies a changed config while running (a Lab config over the API, or a toggle on the phone).
    public func update(_ config: KeepaliveConfig) {
        self.config = isSmoke ? .allOff : config
        if isRunning { apply() }
    }

    public func stop() {
        isRunning = false
        audio.stop()
        location.stop()
        awake.stop()
        onChange?()
    }

    public func foregroundChanged(_ isForeground: Bool) {
        foreground = isForeground
        awake.foregroundChanged(isForeground)
        location.refreshLastUpdate()
    }

    private func apply() {
        if config.silentAudio {
            audio.start(variant: config.audioVariant, availability: audit.availability(of: .silentAudio))
        } else {
            audio.stop()
        }

        if config.location {
            location.start(availability: audit.availability(of: .location), requestPermission: !isSmoke)
        } else {
            location.stop()
        }

        if config.foregroundHold || config.stayAwakeWhileCharging {
            awake.start(holdForeground: config.foregroundHold, stayAwakeWhileCharging: config.stayAwakeWhileCharging, isForeground: foreground)
        } else {
            awake.stop()
        }
        onChange?()
    }
}
#endif
