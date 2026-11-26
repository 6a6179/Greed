import Foundation
import GreedHelperProtocol
import GreedLink
import GreedProtocol
import Testing

@Suite struct PresentationTests {
    static func make(_ mode: Mode, _ snapshot: LinkSnapshot?, switchingTo: Mode? = nil, startError: String? = nil) -> Presentation {
        .make(Presentation.Input(mode: mode, switchingTo: switchingTo, startError: startError, snapshot: snapshot, helperState: nil))
    }

    @Test func offHasNoWarnings() {
        let p = Self.make(.off, nil)
        #expect(p.glyph == .off)
        #expect(p.headline == "Greed is off")
    }

    @Test func startErrorWins() {
        let p = Self.make(.off, nil, startError: "ports busy")
        #expect(p.glyph == .problem)
        #expect(p.fix == "ports busy")
    }

    @Test func directReady() throws {
        let p = Self.make(.direct, try TestSnapshot.make())
        #expect(p.glyph == .ready)
        #expect(p.headline == "Ready: iPhone (USB)")
        #expect(p.modeLine == "SOCKS proxy on 127.0.0.1:47080")
        #expect(p.consequence == nil)
    }

    @Test func lanLinkIsNamed() throws {
        let p = Self.make(.direct, try TestSnapshot.make(link: .lan))
        #expect(p.headline == "Ready: iPhone (LAN)")
    }

    @Test func aSilentPhoneIsNotCalledAsleep() throws {
        let p = Self.make(.direct, try TestSnapshot.make(state: .phoneSuspended))
        #expect(p.glyph == .problem)
        #expect(p.headline == "The iPhone is not answering")
        #expect(!p.headline.lowercased().contains("asleep"))
        #expect(p.fix?.contains("locked") == true)
        #expect(p.fix?.contains("suspended") == true)
    }

    @Test func aFailedProbeShowsItsDetailUnderTheNeutralHeadline() throws {
        let p = Self.make(.direct, try TestSnapshot.make(state: .phoneSuspended, detail: "HTTP 500"))
        #expect(p.headline == "The iPhone is not answering")
        #expect(p.fix?.contains("HTTP 500") == true)
    }

    @Test func readyOverLanWithASilentCableSaysSoInANote() throws {
        let p = Self.make(.direct, try TestSnapshot.make(link: .lan, usbSilent: true))
        #expect(p.glyph == .ready)
        #expect(p.headline == "Ready: iPhone (LAN)")
        #expect(p.notes.contains { $0.contains("USB cable is attached") && $0.contains("Using the LAN") })
        #expect(Self.make(.direct, try TestSnapshot.make(link: .lan)).notes.isEmpty)
    }

    @Test func systemProxyReadyAndBlocked() throws {
        let ready = Self.make(.systemProxy, try TestSnapshot.make())
        #expect(ready.headline == "System proxy on: iPhone (USB)")
        #expect(ready.modeLine?.contains("127.0.0.1:47080") == true)

        let blocked = Self.make(.systemProxy, try TestSnapshot.make(state: .noDevice))
        #expect(blocked.glyph == .problem)
        #expect(blocked.headline == "No iPhone found")
        #expect(blocked.consequence == FailPolicy.entry(.proxy, .phoneUnavailable)?.text)
    }

    @Test func tunnelIsFailClosedWhenThePhoneIsGone() throws {
        let p = Self.make(.fullTunnel, try TestSnapshot.make(state: .appNotListening))
        #expect(p.consequence == FailPolicy.entry(.tunnel, .phoneUnavailable)?.text)
        #expect(p.consequence?.contains("Traffic stops") == true)
        // Direct mode has nothing to be closed about.
        #expect(Self.make(.direct, try TestSnapshot.make(state: .appNotListening)).consequence == nil)
    }

    @Test func tunnelLineNamesTheInterface() throws {
        let state = HelperState(mode: .tunnel, tunnelInterface: "utun9", socksPort: 47080, journal: JournalStatus(present: false, serviceCount: 0))
        let p = Presentation.make(Presentation.Input(mode: .fullTunnel, switchingTo: nil, startError: nil, snapshot: try TestSnapshot.make(), helperState: state))
        #expect(p.modeLine == "Full tunnel on utun9, through 127.0.0.1:47080")
    }

    @Test func switchingShowsProgress() throws {
        let p = Self.make(.direct, try TestSnapshot.make(), switchingTo: .fullTunnel)
        #expect(p.glyph == .connecting)
        #expect(p.headline.hasPrefix("Switching on"))
    }

    @Test func everyPhoneStateHasAnExplanation() throws {
        for state in PhoneState.allCases {
            let p = Self.make(.direct, try TestSnapshot.make(state: state, usbmuxReachable: state != .checking))
            #expect(!p.headline.isEmpty)
            if p.glyph == .problem { #expect(p.fix?.isEmpty == false, "\(state) is a problem with no fix") }
        }
    }

    @Test func usbmuxDownAndDeviceChoice() throws {
        #expect(Self.make(.direct, try TestSnapshot.make(state: .noDevice, usbmuxReachable: false)).headline == "Cannot reach usbmuxd")
        #expect(Self.make(.direct, try TestSnapshot.make(needsDeviceChoice: true)).headline == "Choose an iPhone")
        #expect(Self.make(.direct, try TestSnapshot.make(chosenDeviceMissing: true)).headline == "The iPhone you chose is not attached")
    }

    @Test func hotspotAndBypassWarningsAppearOnce() throws {
        let warnings = [
            LinkWarning(kind: .hotspotActive, message: "Personal Hotspot is on."),
            LinkWarning(kind: .hotspotBypass, message: "3.0 MB bypassed Greed in the last 10 min on the interface facing the phone's hotspot."),
        ]
        let p = Self.make(.direct, try TestSnapshot.make(state: .hotspotActive, warnings: warnings))
        #expect(p.warnings.filter { $0.contains("Hotspot") }.count == 1)
        #expect(p.warnings.contains { $0.contains("bypassed Greed") })
        // Without the supervisor's own warning the older line still shows.
        let bare = Self.make(.direct, try TestSnapshot.make(state: .hotspotActive))
        #expect(bare.warnings.contains { $0.contains("Hotspot") })
    }

    @Test func busyPortIsReported() throws {
        let p = Self.make(.direct, try TestSnapshot.make(port: 47083))
        #expect(p.warnings.contains { $0.contains("47083") })
    }

    @Test func failedListener() throws {
        let p = Self.make(.direct, try TestSnapshot.make(phase: "failed"))
        #expect(p.glyph == .problem)
        #expect(p.headline == "The local proxy stopped listening")
    }

    // MARK: Signing expiry

    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func iso(daysFromNow days: Double) -> String { ISO8601DateFormatter().string(from: now.addingTimeInterval(days * 86_400)) }

    private func presentation(expiringInDays days: Double) throws -> Presentation {
        let snapshot = try TestSnapshot.make(phone: .sample(signingExpiry: Self.iso(daysFromNow: days)))
        return .make(Presentation.Input(mode: .direct, switchingTo: nil, startError: nil, snapshot: snapshot, helperState: nil), now: Self.now)
    }

    @Test func aSignatureFarFromExpiryIsNotMentioned() throws {
        let p = try presentation(expiringInDays: 15.5)
        #expect(p.notes.isEmpty && !p.warnings.contains { $0.contains("ignature") })
    }

    @Test func fromFourteenDaysOutTheMenuShowsHowManyDaysAreLeft() throws {
        let p = try presentation(expiringInDays: 10.2)
        #expect(p.notes == ["Signature expires in 10 days"])
        #expect(!p.warnings.contains { $0.contains("ignature") }, "ten days is a note, not a warning")
        #expect(try presentation(expiringInDays: 14.5).notes == ["Signature expires in 14 days"])
    }

    @Test func threeDaysOrLessIsAWarning() throws {
        for days in [3.9, 2.5, 1.2] {
            let p = try presentation(expiringInDays: days)
            #expect(p.warnings.contains { $0.contains("Signature expires in") }, "\(days) days")
            #expect(p.notes.isEmpty)
        }
        #expect(try presentation(expiringInDays: 4.1).notes.count == 1)
        #expect(try presentation(expiringInDays: 0.5).warnings.contains { $0.contains("Signature expires in 12 h") })
    }

    @Test func anExpiredSignatureNamesTheDay() throws {
        let p = try presentation(expiringInDays: -1)
        #expect(p.warnings.contains { $0.contains("expired on") && $0.contains("reinstall") })
    }

    @Test func assessmentBoundaries() {
        let now = Self.now
        func level(_ days: Double) -> SigningExpiry.Level? { SigningExpiry.assess(now.addingTimeInterval(days * 86_400), now: now)?.level }
        #expect(level(15.0) == nil)
        #expect(level(14.99) == .info)
        #expect(level(4.0) == .info)
        #expect(level(3.99) == .warning)
        #expect(level(0.01) == .warning)
        #expect(level(0) == .expired)
        #expect(level(-30) == .expired)
        #expect(SigningExpiry.assess(now.addingTimeInterval(86_400 * 1.5), now: now)?.text == "Signature expires in 1 day. Re-sign and reinstall the iPhone app before then.")
    }

    // MARK: A dead app

    private func fix(state: PhoneState, remembered: Date?) throws -> String? {
        let snapshot = try TestSnapshot.make(state: state)
        return Presentation.make(
            Presentation.Input(mode: .direct, switchingTo: nil, startError: nil, snapshot: snapshot, helperState: nil, rememberedExpiry: remembered),
            now: Self.now).fix
    }

    @Test func aSilentAppWithAPassedRememberedExpiryIsToldToBeResigned() throws {
        let text = try #require(try fix(state: .appNotListening, remembered: Self.now.addingTimeInterval(-86_400)))
        #expect(text.contains("2027-01-14 UTC") && text.contains("re-sign the IPA and reinstall"))
        // Someone who just reinstalled is told what to do next, and that the date is only the last one seen.
        #expect(text.contains("last signature date seen") && text.contains("open Greed on the iPhone"))
        #expect(!text.contains("expired on"))
    }

    @Test func aSilentAppWithoutAPassedExpiryStillGetsTheGenericLine() throws {
        #expect(try fix(state: .appNotListening, remembered: nil) == "Open Greed on the iPhone and tap Start.")
        #expect(try fix(state: .appNotListening, remembered: Self.now.addingTimeInterval(86_400)) == "Open Greed on the iPhone and tap Start.")
    }

    @Test func thePassedDateOnlyChangesTheFixForASilentApp() throws {
        let gone = Self.now.addingTimeInterval(-86_400)
        #expect(try fix(state: .noDevice, remembered: gone) == "Plug the iPhone in with a USB cable and unlock it.")
        #expect(try fix(state: .lockedOrUntrusted, remembered: gone)?.contains("Trust") == true)
    }

    // MARK: What the Mac remembers

    @Test func memoryTiesADeviceToTheInstanceItAnsweredAs() {
        var memory = SigningMemory()
        let date = Self.now.addingTimeInterval(86_400)
        let first = memory.record(instanceID: "phone-1", udid: "UDID-A", expiry: date)
        let again = memory.record(instanceID: "phone-1", udid: "UDID-A", expiry: date)
        #expect(first)
        #expect(!again, "nothing changed, nothing to save")
        #expect(memory.expiry(forDevice: "UDID-A") == date)
        #expect(memory.expiry(forDevice: "UDID-B") == nil)
        #expect(memory.expiry(forDevice: nil) == nil)
        // A re-signed install keeps the instance ID and gets a new date.
        let later = date.addingTimeInterval(7 * 86_400)
        let renewed = memory.record(instanceID: "phone-1", udid: "UDID-A", expiry: later)
        #expect(renewed)
        #expect(memory.expiry(forDevice: "UDID-A") == later)
        // Another phone does not disturb it.
        memory.record(instanceID: "phone-2", udid: "UDID-B", expiry: date)
        #expect(memory.expiry(forDevice: "UDID-A") == later)
    }

    @Test func aStatusIsNeverTiedToADeviceItDidNotComeFrom() throws {
        let aStatus = StatusResponse.sample(instanceID: "phone-A", signingExpiry: "2027-01-14T00:00:00Z")
        // Phone A's last status is still held while device B is selected and closed: nothing says it came from B.
        let wrong = try TestSnapshot.make(state: .appNotListening, phone: aStatus, selectedUDID: "UDID-B")
        var memory = SigningMemory()
        memory.record(from: wrong)
        #expect(memory.expiry(forDevice: "UDID-B") == nil)
        #expect(Presentation.health(try TestSnapshot.make(state: .appNotListening), rememberedExpiry: memory.expiry(forDevice: "UDID-B"), now: Self.now).fix == "Open Greed on the iPhone and tap Start.")
        // The same status, read from A itself, is remembered for A only.
        let right = try TestSnapshot.make(state: .ready, phone: aStatus, phoneUDID: "UDID-A", selectedUDID: "UDID-A")
        let changed = memory.record(from: right)
        #expect(changed)
        #expect(memory.expiry(forDevice: "UDID-A") != nil)
        #expect(memory.expiry(forDevice: "UDID-B") == nil)
    }

    @Test func memorySurvivesAJSONRoundTrip() throws {
        var memory = SigningMemory()
        memory.record(instanceID: "phone-1", udid: "UDID-A", expiry: Self.now)
        let again = try JSONDecoder().decode(SigningMemory.self, from: JSONEncoder().encode(memory))
        #expect(again == memory)
        #expect(again.expiry(forDevice: "UDID-A") == Self.now)
    }
}
