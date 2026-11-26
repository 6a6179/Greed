import Foundation
import GreedPhoneKit
import GreedTestSupport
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

    // MARK: Certificates

    /// A synthetic profile whose plist carries `DeveloperCertificates` as `<data>` elements.
    func blob(expiry: Date?, certificates: [Data]) throws -> Data {
        var dict: [String: Any] = ["Name": "Test Profile", "DeveloperCertificates": certificates]
        if let expiry { dict["ExpirationDate"] = expiry }
        let plist = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        return Data("CMS-HEADER".utf8) + plist + Data("CMS-TRAILER".utf8)
    }

    @Test func certificateExpiriesAreReadFromTheProfile() throws {
        let profile = try #require(ProvisioningProfileParser.parse(try blob(
            expiry: Date(timeIntervalSince1970: 2_000_000_000), certificates: [TestCertificates.utcTime.der, TestCertificates.generalizedTime.der])))
        #expect(profile.certificateExpiries == [Date(timeIntervalSince1970: TestCertificates.utcTime.notAfter), Date(timeIntervalSince1970: TestCertificates.generalizedTime.notAfter)])
        #expect(profile.unreadableCertificates == 0)
        #expect(profile.certificateExpiry == Date(timeIntervalSince1970: TestCertificates.utcTime.notAfter))
    }

    @Test func theEffectiveExpiryIsTheEarliestOfTheProfileAndEveryCertificate() throws {
        let certificate = Date(timeIntervalSince1970: TestCertificates.utcTime.notAfter)  // 2031
        let later = Date(timeIntervalSince1970: TestCertificates.generalizedTime.notAfter)  // 2052
        // The certificate runs out first.
        var p = ProvisioningProfile(expiry: later, certificateExpiries: [certificate, later])
        #expect(p.effectiveExpiry == certificate)
        // The profile runs out first.
        p = ProvisioningProfile(expiry: Date(timeIntervalSince1970: 1_900_000_000), certificateExpiries: [certificate])
        #expect(p.effectiveExpiry == Date(timeIntervalSince1970: 1_900_000_000))
        // A profile without certificates, and certificates without a profile date.
        #expect(ProvisioningProfile(expiry: later).effectiveExpiry == later)
        #expect(ProvisioningProfile(certificateExpiries: [later, certificate]).effectiveExpiry == certificate)
        #expect(ProvisioningProfile().effectiveExpiry == nil)
    }

    @Test func signingInfoReportsTheEffectiveDateAndBothSeparateOnes() throws {
        let profile = try #require(ProvisioningProfileParser.parse(try blob(
            expiry: Date(timeIntervalSince1970: TestCertificates.generalizedTime.notAfter), certificates: [TestCertificates.utcTime.der])))
        let info = SigningInfo(bundleID: "x", backgroundModes: [], profile: profile)
        #expect(info.signingExpiry == "2031-01-04T08:24:27Z", "the certificate is first")
        #expect(info.certificateExpiry == "2031-01-04T08:24:27Z")
        #expect(info.profileExpiry == "2052-11-29T08:24:27Z")
        let now = Date(timeIntervalSince1970: TestCertificates.utcTime.notAfter - 5 * 86_400 - 60)
        #expect(info.daysUntilExpiry(now: now) == 5)
    }

    @Test func aNonDataElementIsCountedAsUnreadableAndTheValidCertificateIsKept() throws {
        let dict: [String: Any] = ["DeveloperCertificates": ["not data", TestCertificates.utcTime.der] as [Any]]
        let plist = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        let profile = try #require(ProvisioningProfileParser.parse(Data("CMS".utf8) + plist))
        #expect(profile.unreadableCertificates == 1)
        #expect(profile.effectiveExpiry == Date(timeIntervalSince1970: TestCertificates.utcTime.notAfter))
    }

    @Test func exactlyNowCountsAsExpired() {
        let at = Date(timeIntervalSince1970: 1_893_456_000)
        let info = SigningInfo(bundleID: "x", backgroundModes: [], profile: ProvisioningProfile(expiry: at))
        #expect(info.daysUntilExpiry(now: at) == -1)
        #expect(info.daysUntilExpiry(now: at.addingTimeInterval(-3_600)) == 0)
    }

    @Test func anUnreadableCertificateIsCountedAndTheRestStillCount() throws {
        let profile = try #require(ProvisioningProfileParser.parse(try blob(
            expiry: nil, certificates: [Data([1, 2, 3]), TestCertificates.utcTime.der])))
        #expect(profile.unreadableCertificates == 1)
        #expect(profile.certificateExpiries.count == 1)
        #expect(profile.effectiveExpiry == Date(timeIntervalSince1970: TestCertificates.utcTime.notAfter))
    }

    @Test func aCertificateAlreadyExpiredAtLaunchIsNotTheSignerAndDoesNotCount() throws {
        let early = Date(timeIntervalSince1970: TestCertificates.utcTime.notAfter)  // 2031
        let late = Date(timeIntervalSince1970: TestCertificates.generalizedTime.notAfter)  // 2052
        let data = try blob(expiry: late, certificates: [TestCertificates.utcTime.der, TestCertificates.generalizedTime.der])

        // Launched while both are valid: the app cannot tell which one signed it, so the earlier one counts.
        var profile = try #require(ProvisioningProfileParser.parse(data, launchedAt: early.addingTimeInterval(-86_400)))
        #expect(profile.effectiveExpiry == early)
        #expect(profile.staleCertificates == 0)

        // Launched after the first one ran out: it did not sign an app that just launched, so a working app is not
        // reported as expired.
        profile = try #require(ProvisioningProfileParser.parse(data, launchedAt: early.addingTimeInterval(86_400)))
        #expect(profile.certificateExpiries == [late])
        #expect(profile.effectiveExpiry == late)
        #expect(profile.staleCertificates == 1)
        let info = SigningInfo(bundleID: "x", backgroundModes: [], profile: profile)
        #expect(try #require(info.daysUntilExpiry(now: early.addingTimeInterval(86_400))) > 0)

        // Exactly at the expiry counts as expired, the same rule as everywhere else.
        profile = try #require(ProvisioningProfileParser.parse(data, launchedAt: early))
        #expect(profile.staleCertificates == 1)

        // Every listed certificate is past its date: only the profile's own date is left.
        profile = try #require(ProvisioningProfileParser.parse(
            try blob(expiry: late, certificates: [TestCertificates.utcTime.der]), launchedAt: early.addingTimeInterval(1)))
        #expect(profile.certificateExpiries.isEmpty)
        #expect(profile.effectiveExpiry == late)

        // Without a launch time nothing is left out (reading someone else's profile).
        profile = try #require(ProvisioningProfileParser.parse(data))
        #expect(profile.certificateExpiries == [early, late])
        #expect(profile.staleCertificates == 0)
    }

    @Test func aProfileWithNoCertificateListStillParses() throws {
        let profile = try #require(ProvisioningProfileParser.parse(try blob(expiry: Date(timeIntervalSince1970: 1_800_000_000))))
        #expect(profile.certificateExpiries.isEmpty)
        #expect(profile.effectiveExpiry == Date(timeIntervalSince1970: 1_800_000_000))
    }
}
