import Foundation
import GreedHelperProtocol
import GreedLink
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

    @Test func signingExpiry() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let iso = ISO8601DateFormatter()
        #expect(Presentation.signingWarning(iso.string(from: now.addingTimeInterval(-10)), now: now)?.contains("expired") == true)
        #expect(Presentation.signingWarning(iso.string(from: now.addingTimeInterval(3600)), now: now)?.contains("expires in") == true)
        #expect(Presentation.signingWarning(iso.string(from: now.addingTimeInterval(10 * 86400)), now: now) == nil)
    }
}
