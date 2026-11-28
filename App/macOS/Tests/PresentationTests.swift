import Foundation
import GreedHelperProtocol
import GreedLink
import GreedProtocol
import Testing

@Suite struct PresentationTests {
    @Test func diagnosticsNamesTheHotspotLinkInPlainWords() {
        #expect(HotspotWords.link(.lan) == "Hotspot")
        #expect(HotspotWords.link(.usb) == "USB")
        #expect(HotspotWords.link(.none) == "None")
    }

    static func make(_ mode: Mode, _ snapshot: LinkSnapshot?, switchingTo: Mode? = nil, startError: String? = nil, killSwitch: Bool = true) -> Presentation {
        .make(Presentation.Input(mode: mode, switchingTo: switchingTo, startError: startError, snapshot: snapshot, helperState: nil, killSwitch: killSwitch))
    }

    @Test func offHasNoWarnings() {
        let p = Self.make(.off, nil)
        #expect(p.glyph == .off)
        #expect(p.headline == "Off")
    }

    @Test func startErrorWins() {
        let p = Self.make(.off, nil, startError: "ports busy")
        #expect(p.glyph == .problem)
        #expect(p.headline == "Proxy port unavailable")
        #expect(p.fix == "ports busy")
    }

    @Test func directReady() throws {
        let p = Self.make(.direct, try TestSnapshot.make())
        #expect(p.glyph == .ready)
        #expect(p.headline == "On")
        #expect(p.modeLine == "SOCKS proxy on 127.0.0.1:47080")
        #expect(p.consequence == nil)
    }

    @Test func lanLinkIsNamed() throws {
        let p = Self.make(.direct, try TestSnapshot.make(link: .lan))
        #expect(p.headline == "On · Hotspot")
    }

    @Test func theHeadlineNeverNamesALinkThatIsNotThere() throws {
        // Ready with no link carrying traffic is only the state word.
        #expect(Self.make(.direct, try TestSnapshot.make(link: LinkKind.none)).headline == "On")
        // A problem, a start and a missing snapshot name no link either.
        #expect(!Self.make(.direct, try TestSnapshot.make(state: .noDevice, link: .lan)).headline.contains("LAN"))
        #expect(Self.make(.direct, nil).headline == "On")
        #expect(Self.make(.direct, try TestSnapshot.make(phone: .sample(isSimulator: true, signingExpiry: nil))).headline == "On · Simulator")
    }

    @Test func aSilentPhoneIsNotCalledAsleep() throws {
        let p = Self.make(.direct, try TestSnapshot.make(state: .phoneSuspended))
        #expect(p.glyph == .problem)
        #expect(p.headline == "iPhone not answering")
        #expect(!p.headline.lowercased().contains("asleep"))
        #expect(p.fix == "Unlock it, open Greed.")
    }

    @Test func aPhoneOffTheNetworkIsNotCalledNotAnswering() throws {
        let p = Self.make(.direct, try TestSnapshot.make(state: .offNetwork))
        #expect(p.glyph == .problem)
        #expect(p.headline == "iPhone not on this network")
        #expect(p.fix == "Join its hotspot or plug in.")
        #expect(p.headline != Self.make(.direct, try TestSnapshot.make(state: .phoneSuspended)).headline)
        #expect(ModeRules.readiness(of: try TestSnapshot.make(state: .offNetwork)) != .serving)
    }

    @Test func aFailedProbeKeepsItsDetailForDiagnostics() throws {
        let snapshot = try TestSnapshot.make(state: .phoneSuspended, detail: "HTTP 500")
        let p = Self.make(.direct, snapshot)
        #expect(p.headline == "iPhone not answering")
        #expect(p.fix?.contains("HTTP 500") == false)
        #expect(snapshot.detail == "HTTP 500")
    }

    @Test func readyOverLanWithASilentCableSaysSoInANote() throws {
        let p = Self.make(.direct, try TestSnapshot.make(link: .lan, usbSilent: true))
        #expect(p.glyph == .ready)
        #expect(p.headline == "On · Hotspot")
        #expect(p.notes == ["USB silent. Using hotspot."])
        #expect(p.warnings.isEmpty)
        #expect(Self.make(.direct, try TestSnapshot.make(link: .lan)).notes.isEmpty)
    }

    @Test func systemProxyReadyAndBlocked() throws {
        let ready = Self.make(.systemProxy, try TestSnapshot.make())
        #expect(ready.headline == "On")
        #expect(ready.consequence == nil)
        #expect(ready.modeLine?.contains("127.0.0.1:47080") == true)

        let blocked = Self.make(.systemProxy, try TestSnapshot.make(state: .noDevice))
        #expect(blocked.glyph == .problem)
        #expect(blocked.headline == "No iPhone")
        #expect(blocked.fix == "Plug in and unlock.")
        #expect(blocked.consequence == "Traffic paused until iPhone returns.")
        // With the kill switch off the Mac goes back to its normal network after the grace period.
        let open = Self.make(.systemProxy, try TestSnapshot.make(state: .noDevice), killSwitch: false)
        #expect(open.consequence == "Switching off in 20 s.")
    }

    @Test func tunnelIsFailClosedWhenThePhoneIsGone() throws {
        let p = Self.make(.fullTunnel, try TestSnapshot.make(state: .appNotListening))
        #expect(p.consequence == "Traffic paused until iPhone returns.")
        // Switching a mode on is not the phone going away.
        #expect(Self.make(.fullTunnel, try TestSnapshot.make(state: .appNotListening), switchingTo: .fullTunnel).consequence == nil)
        // Direct mode has nothing to be closed about.
        #expect(Self.make(.direct, try TestSnapshot.make(state: .appNotListening)).consequence == nil)
    }

    @Test func tunnelLineNamesTheInterface() throws {
        let state = HelperState(mode: .tunnel, tunnelInterface: "utun9", socksPort: 47080, journal: JournalStatus(present: false, serviceCount: 0))
        let p = Presentation.make(Presentation.Input(mode: .fullTunnel, switchingTo: nil, startError: nil, snapshot: try TestSnapshot.make(), helperState: state))
        #expect(p.modeLine == "Full tunnel on utun9, through 127.0.0.1:47080")
    }

    @Test func switchingDoesNotChangeTheHeader() throws {
        for snapshot in [try TestSnapshot.make(), try TestSnapshot.make(link: .lan), try TestSnapshot.make(phone: .sample(isSimulator: true, signingExpiry: nil))] {
            let idle = Self.make(.direct, snapshot)
            let switching = Self.make(.direct, snapshot, switchingTo: .fullTunnel)
            #expect(switching == idle)
            #expect(switching.glyph == .ready)
        }
        #expect(Self.make(.direct, try TestSnapshot.make(link: .lan), switchingTo: .systemProxy).headline == "On · Hotspot")
    }

    @Test func switchingWithAProblemShowsTheProblem() throws {
        let p = Self.make(.direct, try TestSnapshot.make(state: .noDevice), switchingTo: .fullTunnel)
        #expect(p.glyph == .problem)
        #expect(p.headline == "No iPhone")
        #expect(p.fix == "Plug in and unlock.")
        #expect(p.consequence == nil)
    }

    @Test func beforeTheFirstSnapshotTheHeaderSaysOn() {
        let p = Self.make(.direct, nil)
        #expect(p.glyph == .connecting)
        #expect(p.headline == "On")
        #expect(p.fix == nil)
        #expect(p.warnings.isEmpty && p.consequence == nil)
        #expect(Self.make(.direct, nil, switchingTo: .systemProxy) == p)
    }

    @Test func theFirstProbeSaysOnWhetherOrNotUSBIsUp() throws {
        for reachable in [true, false] {
            let p = Self.make(.direct, try TestSnapshot.make(state: .checking, usbmuxReachable: reachable))
            #expect(p.glyph == .connecting)
            #expect(p.headline == "On")
            #expect(p.fix == nil)
            let health = Presentation.health(try TestSnapshot.make(state: .checking, usbmuxReachable: reachable))
            #expect(health.glyph == .connecting && health.headline == "On" && health.fix == nil)
        }
    }

    @Test func noHeaderEverSaysStartingOrLooking() throws {
        let modes: [Mode?] = [nil] + Mode.allCases.map { Optional($0) }
        var snapshots: [LinkSnapshot?] = [nil]
        for state in PhoneState.allCases {
            for reachable in [true, false] { snapshots.append(try TestSnapshot.make(state: state, usbmuxReachable: reachable)) }
        }
        for mode in Mode.allCases {
            for switching in modes {
                for snapshot in snapshots {
                    let p = Self.make(mode, snapshot, switchingTo: switching)
                    #expect(!p.headline.isEmpty)
                    #expect(!p.headline.contains("Starting") && !p.headline.contains("Looking"), "\(mode) \(String(describing: switching)): \(p.headline)")
                }
            }
        }
    }

    @Test func connectingLooksHollowLikeOff() {
        #expect(Glyph.connecting.symbolName == Glyph.off.symbolName)
        #expect(Glyph.connecting.symbolName != Glyph.ready.symbolName)
        #expect(Glyph.connecting.rawValue == "connecting")
    }

    @Test func connectingStillMeansTheActivationWaits() throws {
        #expect(ModeRules.readiness(of: try TestSnapshot.make(state: .checking)) == .unknown)
        #expect(ModeRules.readiness(of: try TestSnapshot.make(state: .checking, usbmuxReachable: false)) == .unknown)
        #expect(ModeRules.readiness(of: nil) == .unknown)
    }

    @Test func everyPhoneStateHasAnExplanation() throws {
        for state in PhoneState.allCases {
            let p = Self.make(.direct, try TestSnapshot.make(state: state, usbmuxReachable: state != .checking))
            #expect(!p.headline.isEmpty)
            if p.glyph == .problem { #expect(p.fix?.isEmpty == false, "\(state) is a problem with no fix") }
        }
    }

    @Test func usbmuxDownAndDeviceChoice() throws {
        #expect(Self.make(.direct, try TestSnapshot.make(state: .noDevice, usbmuxReachable: false)).headline == "USB service unreachable")
        #expect(Self.make(.direct, try TestSnapshot.make(needsDeviceChoice: true)).headline == "Choose an iPhone")
        #expect(Self.make(.direct, try TestSnapshot.make(chosenDeviceMissing: true)).headline == "Chosen iPhone missing")
    }

    @Test func theBypassWarningIsMappedAndTheHotspotWarningIsOnlyANote() throws {
        var lan = LanStatus.disabled
        lan.bypassedBytes = 3 << 20
        let library = "3.0 MB bypassed Greed in the last 10 min on the interface facing the phone's hotspot."
        let warnings = [
            LinkWarning(kind: .hotspotActive, message: "Personal Hotspot is on."),
            LinkWarning(kind: .hotspotBypass, message: library),
        ]
        let p = Self.make(.direct, try TestSnapshot.make(state: .hotspotActive, warnings: warnings, lan: lan))
        #expect(p.warnings == ["\(Format.bytes(3 << 20)) bypassed Greed. Check hotspot."])
        #expect(p.notes == ["Personal Hotspot is on."])
        // Without the supervisor's own warning the short note stands in for it.
        let bare = Self.make(.direct, try TestSnapshot.make(state: .hotspotActive))
        #expect(bare.warnings.isEmpty)
        #expect(bare.notes == ["Hotspot on."])
        // The library text for a hotspot fallback the phone does not accept stays whole, in the notes.
        let armed = LinkWarning(kind: .lanNotArmed, message: "Hotspot access is off on the iPhone.")
        let notArmed = Self.make(.direct, try TestSnapshot.make(warnings: [armed]))
        #expect(notArmed.warnings.isEmpty && notArmed.notes == [armed.message])
    }

    @Test func fallbackOnWithTheSwitchOffOnThePhoneSaysSoInTheLibrarysOwnWords() throws {
        let off = StatusResponse.sample(signingExpiry: nil)
        #expect(off.lanAccess == .off)
        let warnings = LinkWarnings.compute(phone: off, link: .usb, lanEnabled: true, bypassedBytes: 0, bypassWindowMinutes: 10)
        let p = Self.make(.direct, try TestSnapshot.make(warnings: warnings, phone: off))
        #expect(p.warnings.isEmpty)
        #expect(p.notes == ["Hotspot access is off on the iPhone."])
    }

    @Test func theMenuAndDiagnosticsWords() {
        #expect(HotspotWords.fallbackTitle == "Hotspot fallback")
        #expect(HotspotWords.fallbackHelp == "Uses the iPhone's hotspot when the cable is out.")
        #expect(HotspotWords.access(.off) == "Off")
        #expect(HotspotWords.access(.on) == "On")
        #expect(HotspotWords.access(nil) == "unknown")
    }

    @Test func aPhoneAtItsConnectionLimitIsAWarning() throws {
        let p = Self.make(.direct, try TestSnapshot.make(link: .lan, phoneAtConnectionLimit: true))
        #expect(p.warnings == ["iPhone at its connection limit."])
        #expect(Self.make(.direct, try TestSnapshot.make(link: .lan)).warnings.isEmpty)
    }

    @Test func aBusyPortIsANote() throws {
        let p = Self.make(.direct, try TestSnapshot.make(port: 47083))
        #expect(p.notes == ["Port changed to 47083."])
        #expect(p.warnings.isEmpty)
    }

    @Test func failedListener() throws {
        let p = Self.make(.direct, try TestSnapshot.make(phase: "failed"))
        #expect(p.glyph == .problem)
        #expect(p.headline == "Proxy stopped")
        #expect(p.fix == "Turn Greed off, then on.")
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
        #expect(p.notes == ["Phone signature ends in 10 days"])
        #expect(!p.warnings.contains { $0.contains("ignature") }, "ten days is a note, not a warning")
        #expect(try presentation(expiringInDays: 14.5).notes == ["Phone signature ends in 14 days"])
    }

    @Test func threeDaysOrLessIsAWarning() throws {
        for days in [3.9, 2.5, 1.2] {
            let p = try presentation(expiringInDays: days)
            #expect(p.warnings.contains { $0.contains("Phone signature ends in") && $0.hasSuffix("Re-sign.") }, "\(days) days")
            #expect(p.notes.isEmpty)
        }
        #expect(try presentation(expiringInDays: 4.1).notes.count == 1)
        #expect(try presentation(expiringInDays: 0.5).warnings.contains { $0.contains("Phone signature ends in 12 h") })
    }

    @Test func anExpiredSignatureNamesTheDay() throws {
        let p = try presentation(expiringInDays: -1)
        #expect(p.warnings == ["Phone signature expired. Re-sign, reinstall."])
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
        #expect(SigningExpiry.assess(now.addingTimeInterval(86_400 * 1.5), now: now)?.text == "Phone signature ends in 1 day. Re-sign.")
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
        // Someone who just reinstalled is told what to do next, and the date is named as the day it ended.
        #expect(text == "Signature ended 2027-01-14 UTC. Reinstall, or open it and tap Start.")
    }

    @Test func aSilentAppWithoutAPassedExpiryStillGetsTheGenericLine() throws {
        #expect(try fix(state: .appNotListening, remembered: nil) == "Open it on the iPhone, tap Start.")
        #expect(try fix(state: .appNotListening, remembered: Self.now.addingTimeInterval(86_400)) == "Open it on the iPhone, tap Start.")
    }

    @Test func thePassedDateOnlyChangesTheFixForASilentApp() throws {
        let gone = Self.now.addingTimeInterval(-86_400)
        #expect(try fix(state: .noDevice, remembered: gone) == "Plug in and unlock.")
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
        #expect(Presentation.health(try TestSnapshot.make(state: .appNotListening), rememberedExpiry: memory.expiry(forDevice: "UDID-B"), now: Self.now).fix == "Open it on the iPhone, tap Start.")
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
