import Foundation
import GreedProtocol

/// What survives a relaunch. Lab mode itself is deliberately absent: it starts off every time, so a forgotten switch
/// cannot leave the test API open for the next session.
public struct PhoneSettings: Equatable, Sendable {
    public var lab: LabConfig
    public var security: SecurityConfig

    public init(lab: LabConfig, security: SecurityConfig) {
        self.lab = lab
        self.security = security
    }

    public static func defaults(isSimulator: Bool) -> PhoneSettings {
        isSimulator
            ? PhoneSettings(lab: .simulatorDefault, security: .simulatorDefault)
            : PhoneSettings(lab: .deviceDefault, security: .deviceDefault)
    }

    /// Smoke runs touch no stored state and never reach beyond loopback. The target guard is off because it refuses
    /// loopback targets, and a loopback origin is the only hermetic one a simulator test has.
    public static var smoke: PhoneSettings {
        var settings = defaults(isSimulator: true)
        settings.security.targetGuardEnabled = false
        return settings
    }
}

/// Namespaced `UserDefaults` storage for `PhoneSettings`. Pass a private suite in tests.
public struct PhoneSettingsStore {
    public static let labKey = "greed.settings.lab"
    public static let securityKey = "greed.settings.security"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Falls back to the platform defaults for anything missing or undecodable. A stored `open` LAN access is dropped.
    public func load(isSimulator: Bool) -> PhoneSettings {
        let fallback = PhoneSettings.defaults(isSimulator: isSimulator)
        let lab = defaults.data(forKey: Self.labKey).flatMap { try? JSONDecoder().decode(LabConfig.self, from: $0) }
        let security = defaults.data(forKey: Self.securityKey).flatMap { try? JSONDecoder().decode(SecurityConfig.self, from: $0) }
        return PhoneSettings(lab: lab ?? fallback.lab, security: (security ?? fallback.security).sanitizedForLaunch())
    }

    public func save(_ settings: PhoneSettings) {
        saveLab(settings.lab)
        saveSecurity(settings.security)
    }

    public func saveLab(_ lab: LabConfig) {
        if let data = try? JSONEncoder().encode(lab) { defaults.set(data, forKey: Self.labKey) }
    }

    /// `open` is stored as `off`, so even a crash while it is on cannot bring it back.
    public func saveSecurity(_ security: SecurityConfig) {
        if let data = try? JSONEncoder().encode(security.sanitizedForLaunch()) { defaults.set(data, forKey: Self.securityKey) }
    }

    public func wipe() {
        defaults.removeObject(forKey: Self.labKey)
        defaults.removeObject(forKey: Self.securityKey)
    }
}
