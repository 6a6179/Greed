import Foundation

/// The parts of `embedded.mobileprovision` the app reports. The file is a CMS signed blob whose payload is an XML
/// property list, so the plist can be cut out by its markers without any CMS or private API.
public struct ProvisioningProfile: Sendable, Equatable {
    public var name: String?
    public var expiry: Date?
    public var creation: Date?

    public init(name: String? = nil, expiry: Date? = nil, creation: Date? = nil) {
        self.name = name
        self.expiry = expiry
        self.creation = creation
    }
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

    public static func parse(_ blob: Data) -> ProvisioningProfile? {
        guard let plist = extractPlist(from: blob),
              let object = try? PropertyListSerialization.propertyList(from: plist, options: [], format: nil),
              let dict = object as? [String: Any] else { return nil }
        return ProvisioningProfile(
            name: dict["Name"] as? String,
            expiry: dict["ExpirationDate"] as? Date,
            creation: dict["CreationDate"] as? Date
        )
    }
}
