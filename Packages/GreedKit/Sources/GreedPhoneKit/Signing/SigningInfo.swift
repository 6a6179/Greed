import Foundation

/// Facts about how this copy of the app was installed, read at runtime so nothing depends on the bundle ID a
/// re-signer chose.
public struct SigningInfo: Sendable, Equatable {
    public var bundleID: String
    /// `UIBackgroundModes` exactly as the running bundle declares it.
    public var backgroundModes: [String]
    public var profile: ProvisioningProfile?

    public init(bundleID: String, backgroundModes: [String], profile: ProvisioningProfile?) {
        self.bundleID = bundleID
        self.backgroundModes = backgroundModes
        self.profile = profile
    }

    /// ISO 8601 UTC, nil when there is no embedded profile (simulator, App Store style installs).
    public var signingExpiry: String? { profile?.expiry.map(Self.isoString) }

    public static func isoString(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle())
    }

    /// Whole days left, negative once expired.
    public func daysUntilExpiry(now: Date = Date()) -> Int? {
        guard let expiry = profile?.expiry else { return nil }
        return Int((expiry.timeIntervalSince(now) / 86_400).rounded(.down))
    }

    public static func current(bundle: Bundle = .main) -> SigningInfo {
        let modes = (bundle.object(forInfoDictionaryKey: "UIBackgroundModes") as? [Any])?.compactMap { $0 as? String } ?? []
        var profile: ProvisioningProfile?
        if let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
           let blob = try? Data(contentsOf: url) {
            profile = ProvisioningProfileParser.parse(blob)
        }
        return SigningInfo(bundleID: bundle.bundleIdentifier ?? "", backgroundModes: modes, profile: profile)
    }
}
