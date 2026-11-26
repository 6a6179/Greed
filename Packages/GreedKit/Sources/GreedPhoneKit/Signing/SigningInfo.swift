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

    /// The date the app stops launching: the earlier of the profile's and the certificates' (ISO 8601 UTC). Nil when there
    /// is no embedded profile (simulator, App Store style installs).
    public var signingExpiry: String? { profile?.effectiveExpiry.map(Self.isoString) }
    public var profileExpiry: String? { profile?.expiry.map(Self.isoString) }
    public var certificateExpiry: String? { profile?.certificateExpiry.map(Self.isoString) }

    public static func isoString(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle())
    }

    public var effectiveExpiryDate: Date? { profile?.effectiveExpiry }

    /// Whole days left, negative once expired. Exactly now counts as expired (-1), the same as on the Mac.
    public func daysUntilExpiry(now: Date = Date()) -> Int? {
        guard let expiry = profile?.effectiveExpiry else { return nil }
        let left = expiry.timeIntervalSince(now)
        if left <= 0 { return min(-1, Int((left / 86_400).rounded(.down))) }
        return Int((left / 86_400).rounded(.down))
    }

    public static func current(bundle: Bundle = .main) -> SigningInfo {
        let modes = (bundle.object(forInfoDictionaryKey: "UIBackgroundModes") as? [Any])?.compactMap { $0 as? String } ?? []
        var profile: ProvisioningProfile?
        if let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
           let blob = try? Data(contentsOf: url) {
            // Read once, at launch: a certificate in the list that is already past its date cannot be this app's signer.
            profile = ProvisioningProfileParser.parse(blob, launchedAt: Date())
        }
        return SigningInfo(bundleID: bundle.bundleIdentifier ?? "", backgroundModes: modes, profile: profile)
    }
}
