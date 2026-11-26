import Foundation

public enum KeepAwakePolicy {
    /// The idle timer is held off only while the app is on screen and serving: either the foreground hold is on, or
    /// "stay awake while charging" is on and the phone is on power.
    public static func shouldDisableIdleTimer(
        running: Bool, foreground: Bool, holdForeground: Bool, stayAwakeWhileCharging: Bool, charging: Bool
    ) -> Bool {
        guard running, foreground else { return false }
        return holdForeground || (stayAwakeWhileCharging && charging)
    }
}

/// Slow wandering of the dim overlay's readout so a static glyph never sits on the same pixels for hours.
public enum DimOverlayDrift {
    /// Position as a fraction of the available width and height, always within 0.1 ... 0.9.
    public static func fraction(atSeconds t: Double) -> (x: Double, y: Double) {
        (0.5 + 0.4 * sin(t / 97), 0.5 + 0.4 * sin(t / 131 + 1.3))
    }
}
