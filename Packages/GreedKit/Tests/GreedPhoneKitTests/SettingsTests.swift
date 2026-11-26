import Foundation
import GreedPhoneKit
import GreedProtocol
import Testing

@Suite("Stored settings and launch options")
struct SettingsTests {
    @Test func defaultsFollowThePlatform() {
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = PhoneSettingsStore(defaults: defaults)
        #expect(store.load(isSimulator: true) == PhoneSettings(lab: .simulatorDefault, security: .simulatorDefault))
        #expect(store.load(isSimulator: false) == PhoneSettings(lab: .deviceDefault, security: .deviceDefault))
        #expect(PhoneSettings.smoke.security.bindStrategy == .loopbackOnly)
        #expect(PhoneSettings.smoke.lab.egressPolicy == .systemDefault)
        #expect(PhoneSettings.smoke.lab.keepalive == .allOff)
    }

    @Test func roundTrips() {
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = PhoneSettingsStore(defaults: defaults)
        var lab = LabConfig.deviceDefault
        lab.egressPolicy = .cellularInterface
        lab.ipv4LiteralStrategy = .pref64
        lab.keepalive.audioVariant = .lowNoise
        lab.keepalive.location = false
        let security = SecurityConfig(bindStrategy: .wildcard, lanAccess: .authenticated, targetGuardEnabled: false)
        store.save(PhoneSettings(lab: lab, security: security))
        #expect(store.load(isSimulator: false) == PhoneSettings(lab: lab, security: security))
    }

    @Test func openLanAccessIsNeverStored() throws {
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = PhoneSettingsStore(defaults: defaults)
        store.saveSecurity(SecurityConfig(bindStrategy: .wildcard, lanAccess: .open, targetGuardEnabled: true))
        let raw = try #require(defaults.data(forKey: PhoneSettingsStore.securityKey))
        #expect(try JSONDecoder().decode(SecurityConfig.self, from: raw).lanAccess == .off)
        #expect(store.load(isSimulator: false).security.lanAccess == .off)
    }

    @Test func openLanAccessWrittenBehindOurBackIsDroppedOnLoad() throws {
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let planted = SecurityConfig(bindStrategy: .wildcardNoCellular, lanAccess: .open, targetGuardEnabled: true)
        defaults.set(try JSONEncoder().encode(planted), forKey: PhoneSettingsStore.securityKey)
        let loaded = PhoneSettingsStore(defaults: defaults).load(isSimulator: false)
        #expect(loaded.security.lanAccess == .off)
        #expect(loaded.security.targetGuardEnabled)
    }

    @Test func undecodableValuesFallBackToDefaults() {
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(Data("junk".utf8), forKey: PhoneSettingsStore.labKey)
        defaults.set(Data("{}".utf8), forKey: PhoneSettingsStore.securityKey)
        #expect(PhoneSettingsStore(defaults: defaults).load(isSimulator: false) == .defaults(isSimulator: false))
    }

    @Test func wipeForgetsEverything() {
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = PhoneSettingsStore(defaults: defaults)
        var lab = LabConfig.deviceDefault
        lab.egressPolicy = .systemDefault
        store.save(PhoneSettings(lab: lab, security: .deviceDefault))
        store.wipe()
        #expect(store.load(isSimulator: false).lab == .deviceDefault)
    }

    @Test func keysAreNamespaced() {
        #expect(PhoneSettingsStore.labKey.hasPrefix("greed."))
        #expect(PhoneSettingsStore.securityKey.hasPrefix("greed."))
        #expect(ExitMarkerStore.key.hasPrefix("greed."))
    }

    @Test func launchArgumentsParse() {
        #expect(LaunchOptions(arguments: []) == LaunchOptions())
        #expect(LaunchOptions(arguments: ["app", "-greed.autostart", "YES"]).autostart)
        #expect(LaunchOptions(arguments: ["-greed.smoke", "true"]).smoke)
        #expect(LaunchOptions(arguments: ["-greed.smoke", "1", "-greed.autostart", "yes"]) == LaunchOptions(autostart: true, smoke: true))
        #expect(!LaunchOptions(arguments: ["-greed.autostart", "NO"]).autostart)
        #expect(!LaunchOptions(arguments: ["-greed.autostart", "0"]).autostart)
        #expect(LaunchOptions(arguments: ["-greed.autostart"]).autostart)
        #expect(LaunchOptions(arguments: ["-greed.autostart", "-greed.smoke", "YES"]).autostart)
        #expect(LaunchOptions(arguments: ["-greed.labmode", "YES"]).labMode)
        #expect(!LaunchOptions(arguments: ["greed.autostart", "YES"]).autostart)
        #expect(!LaunchOptions(arguments: ["-greed.autostartx", "YES"]).autostart)
    }
}
