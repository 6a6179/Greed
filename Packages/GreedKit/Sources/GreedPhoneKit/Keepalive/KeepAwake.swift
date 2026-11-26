#if os(iOS)
import Foundation
import GreedProtocol
import Observation
import UIKit

/// The foreground layer: keeps the screen from auto-locking while the app is on screen and serving, and holds the
/// state the dim overlay needs. The overlay itself is drawn by the app.
@MainActor @Observable
public final class KeepAwake {
    public private(set) var state: KeepaliveLayerState = .off
    /// True while the idle timer is actually disabled.
    public private(set) var idleTimerHeld = false
    public private(set) var isCharging = false
    public private(set) var isOverlayVisible = false
    @ObservationIgnored public var onChange: (() -> Void)?

    @ObservationIgnored private var holdForeground = false
    @ObservationIgnored private var stayAwakeWhileCharging = false
    @ObservationIgnored private var running = false
    @ObservationIgnored private var foreground = true
    @ObservationIgnored private var observer: (any NSObjectProtocol)?

    public init() {}

    public func start(holdForeground: Bool, stayAwakeWhileCharging: Bool, isForeground: Bool) {
        self.holdForeground = holdForeground
        self.stayAwakeWhileCharging = stayAwakeWhileCharging
        self.foreground = isForeground
        running = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        isCharging = Self.charging(UIDevice.current.batteryState)
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isCharging = Self.charging(UIDevice.current.batteryState)
                    self.reevaluate()
                }
            }
        }
        reevaluate()
    }

    public func update(holdForeground: Bool, stayAwakeWhileCharging: Bool) {
        guard running else { return }
        self.holdForeground = holdForeground
        self.stayAwakeWhileCharging = stayAwakeWhileCharging
        reevaluate()
    }

    public func stop() {
        running = false
        isOverlayVisible = false
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        reevaluate()
    }

    public func foregroundChanged(_ isForeground: Bool) {
        foreground = isForeground
        if !isForeground { isOverlayVisible = false }
        reevaluate()
    }

    public func showOverlay() {
        guard running, foreground else { return }
        isOverlayVisible = true
    }

    public func hideOverlay() {
        isOverlayVisible = false
    }

    private func reevaluate() {
        let hold = KeepAwakePolicy.shouldDisableIdleTimer(
            running: running, foreground: foreground, holdForeground: holdForeground,
            stayAwakeWhileCharging: stayAwakeWhileCharging, charging: isCharging
        )
        UIApplication.shared.isIdleTimerDisabled = hold
        idleTimerHeld = hold
        let wantsAnything = holdForeground || stayAwakeWhileCharging
        let new: KeepaliveLayerState
        if !running || !wantsAnything {
            new = .off
        } else if hold {
            new = .active
        } else if !foreground {
            new = .interrupted("App is not on screen.")
        } else {
            new = .interrupted("Waiting for power: stay-awake applies only while charging.")
        }
        if new != state {
            state = new
            onChange?()
        }
    }

    private static func charging(_ state: UIDevice.BatteryState) -> Bool {
        state == .charging || state == .full
    }
}
#endif
