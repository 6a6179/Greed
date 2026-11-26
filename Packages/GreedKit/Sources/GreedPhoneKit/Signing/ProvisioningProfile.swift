import Foundation
import GreedSupport

/// The parts of `embedded.mobileprovision` the app reports. The file is a CMS signed blob whose payload is an XML
/// property list, so the plist can be cut out by its markers without any CMS or private API.
public struct ProvisioningProfile: Sendable, Equatable {
    public var name: String?
    /// The profile's own `ExpirationDate`.
    public var expiry: Date?
    public var creation: Date?
    /// The `notAfter` of every certificate in `DeveloperCertificates` that could be read and could be the one that signed
    /// this app (see `staleCertificates`).
    public var certificateExpiries: [Date]
    /// How many of those certificates could not be read. Their expiry is unknown, so the date below may be too late.
    public var unreadableCertificates: Int
    /// Certificates the profile lists that had already expired when this app was launched. A profile names every
    /// certificate allowed to sign with it, not the one that did; the app launched, so none of these signed it, and they
    /// are left out of `certificateExpiries`.
    public var staleCertificates: Int

    public init(
        name: String? = nil, expiry: Date? = nil, creation: Date? = nil, certificateExpiries: [Date] = [],
        unreadableCertificates: Int = 0, staleCertificates: Int = 0
    ) {
        self.name = name
        self.expiry = expiry
        self.creation = creation
        self.certificateExpiries = certificateExpiries
        self.unreadableCertificates = unreadableCertificates
        self.staleCertificates = staleCertificates
    }

    /// The earliest certificate expiry. A re-signed app stops launching when the certificate expires, which can be well
    /// before the profile does.
    public var certificateExpiry: Date? { certificateExpiries.min() }

    /// The earlier of the profile's date and every certificate's that could have signed the app: the date it stops
    /// launching. With several certificates in the profile the app cannot tell which one signed it, so this is the
    /// earliest of them and can be earlier than the real date; `scripts/inspect-signed-ipa.sh` reads the real signer.
    public var effectiveExpiry: Date? { (certificateExpiries + [expiry].compactMap { $0 }).min() }
}

public enum ProvisioningProfileParser {
    /// The bytes from `<?xml` to the last `</plist>`, or nil when the blob has no embedded plist.
    public static func extractPlist(from blob: Data) -> Data? {
        let open = Data("<?xml".utf8)
        let close = Data("</plist>".utf8)
        guard let start = blob.range(of: open),
              let end = blob.range(of: close, options: .backwards),
              end.upperBound > start.lowerBound else { return nil }
        return blob.subdata(in: start.lowerBound..<end.upperBound)
    }

    /// - Parameter launchedAt: when the running app was launched, for the app's own profile. A certificate that had
    ///   already expired by then did not sign the app (it launched), so it is counted as stale instead of making a
    ///   working app look expired. Nil keeps every certificate.
    public static func parse(_ blob: Data, launchedAt: Date? = nil) -> ProvisioningProfile? {
        guard let plist = extractPlist(from: blob),
              let object = try? PropertyListSerialization.propertyList(from: plist, options: [], format: nil),
              let dict = object as? [String: Any] else { return nil }
        // Read as [Any]: one element that is not data must not make every other certificate vanish.
        let raw = dict["DeveloperCertificates"] as? [Any] ?? []
        let certificates = raw.compactMap { $0 as? Data }
        let periods = certificates.map { X509Validity.period(ofDER: $0)?.notAfter }
        let readable = periods.compactMap { $0 }
        let live = launchedAt.map { launch in readable.filter { $0 > launch } } ?? readable
        return ProvisioningProfile(
            name: dict["Name"] as? String,
            expiry: dict["ExpirationDate"] as? Date,
            creation: dict["CreationDate"] as? Date,
            certificateExpiries: live,
            unreadableCertificates: periods.filter { $0 == nil }.count + (raw.count - certificates.count),
            staleCertificates: readable.count - live.count
        )
    }
}
