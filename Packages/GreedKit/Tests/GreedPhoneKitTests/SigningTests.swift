import Foundation
import GreedPhoneKit
import Testing

@Suite("Provisioning profile and signing info")
struct SigningTests {
    /// A stand-in for the CMS envelope: DER-looking bytes, the XML plist, then a signature-looking tail.
    func blob(expiry: Date?, name: String? = "Test Profile") throws -> Data {
        var dict: [String: Any] = ["TeamName": "Someone", "UUID": "1234"]
        if let expiry { dict["ExpirationDate"] = expiry }
        if let name { dict["Name"] = name }
        dict["CreationDate"] = Date(timeIntervalSince1970: 1_700_000_000)
        let plist = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        var out = Data([0x30, 0x82, 0x0A, 0x3C, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02, 0xA0, 0x80, 0x3C, 0x3F])
        out.append(plist)
        out.append(Data([0x00, 0x00, 0x31, 0x82, 0x01, 0x00, 0x30, 0x81, 0xFF, 0x3C, 0x2F]))
        return out
    }

    @Test func extractsThePlistBetweenTheMarkers() throws {
        let data = try blob(expiry: Date(timeIntervalSince1970: 1_800_000_000))
        let plist = try #require(ProvisioningProfileParser.extractPlist(from: data))
        #expect(String(decoding: plist.prefix(5), as: UTF8.self) == "<?xml")
        #expect(String(decoding: plist.suffix(8), as: UTF8.self) == "</plist>")
    }

    @Test func parsesExpiryNameAndCreation() throws {
        let expiry = Date(timeIntervalSince1970: 1_800_000_000)
        let profile = try #require(ProvisioningProfileParser.parse(try blob(expiry: expiry)))
        #expect(profile.expiry == expiry)
        #expect(profile.name == "Test Profile")
        #expect(profile.creation == Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test func missingExpiryParsesWithNilExpiry() throws {
        let profile = try #require(ProvisioningProfileParser.parse(try blob(expiry: nil, name: nil)))
        #expect(profile.expiry == nil && profile.name == nil)
    }

    @Test func blobsWithoutAPlistAreRejected() {
        #expect(ProvisioningProfileParser.extractPlist(from: Data()) == nil)
        #expect(ProvisioningProfileParser.extractPlist(from: Data([1, 2, 3, 4])) == nil)
        #expect(ProvisioningProfileParser.parse(Data("<?xml but no end".utf8)) == nil)
        // A close marker before the open marker must not produce a negative range.
        #expect(ProvisioningProfileParser.extractPlist(from: Data("</plist> then <?xml".utf8)) == nil)
        // Valid markers around something that is not a plist.
        #expect(ProvisioningProfileParser.parse(Data("<?xml garbage </plist>".utf8)) == nil)
    }

    @Test func expiryIsAnISOStringInUTC() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let info = SigningInfo(bundleID: "x", backgroundModes: [], profile: ProvisioningProfile(expiry: date))
        #expect(info.signingExpiry == "2027-01-15T08:00:00Z")
    }

    @Test func noProfileMeansNoExpiry() {
        let info = SigningInfo(bundleID: "x", backgroundModes: ["audio"], profile: nil)
        #expect(info.signingExpiry == nil)
        #expect(info.daysUntilExpiry() == nil)
    }

    @Test func daysUntilExpiryRoundsDownAndGoesNegative() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func days(_ offset: Double) -> Int? {
            SigningInfo(bundleID: "", backgroundModes: [], profile: ProvisioningProfile(expiry: now.addingTimeInterval(offset)))
                .daysUntilExpiry(now: now)
        }
        #expect(days(86_400 * 6.5) == 6)
        #expect(days(3600) == 0)
        #expect(days(-3600) == -1)
    }

    @Test func currentReadsTheTestBundleWithoutCrashing() {
        let info = SigningInfo.current()
        #expect(info.profile == nil)
    }
}
