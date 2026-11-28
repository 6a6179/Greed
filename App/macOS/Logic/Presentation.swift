import Foundation
import GreedHelperProtocol
import GreedLink
import GreedProtocol

/// What the menu bar icon shows: four states in three looks. Connecting lasts until the phone has answered and is
/// hollow like Off, because filled would read as working.
enum Glyph: String, Equatable {
    case off, connecting, ready, problem

    var symbolName: String {
        switch self {
        case .off: "arrow.up.arrow.down.circle"
        case .connecting: "arrow.up.arrow.down.circle"
        case .ready: "arrow.up.arrow.down.circle.fill"
        case .problem: "exclamationmark.triangle.fill"
        }
    }

    var accessibilityName: String {
        switch self {
        case .off: "off"
        case .connecting: "connecting"
        case .ready: "ready"
        case .problem: "problem"
        }
    }
}

/// What the menu says about the current situation. Pure, so every health state can be checked without a phone.
struct Presentation: Equatable {
    var glyph: Glyph
    var headline: String
    /// One line telling the user what to do next. Nil when nothing needs doing.
    var fix: String?
    var warnings: [String]
    /// Things worth knowing that are not problems yet, such as a signature that runs out in ten days.
    var notes: [String] = []

    /// What the menu line says about the active mode, e.g. "System proxy on 127.0.0.1:47080".
    var modeLine: String?
    /// What happens to the Mac's traffic while the phone cannot carry it. Set only in modes that change the network.
    var consequence: String?

    struct Input: Equatable {
        var mode: Mode
        /// A mode the user asked for that is still being switched on.
        var switchingTo: Mode?
        var startError: String?
        var snapshot: LinkSnapshot?
        /// The helper's state while connected.
        var helperState: HelperState?
        /// The last signing expiry seen for the selected iPhone, kept by the app, for when the iPhone app stops answering.
        var rememberedExpiry: Date?
        /// Decides what the consequence line says when the phone cannot carry traffic in a helper mode.
        var killSwitch: Bool = true
    }

    static func make(_ input: Input, now: Date = Date()) -> Presentation {
        if let startError = input.startError {
            return Presentation(glyph: .problem, headline: "Proxy port unavailable", fix: startError, warnings: [])
        }
        guard input.mode != .off else {
            return Presentation(glyph: .off, headline: "Off", fix: nil, warnings: [])
        }
        guard let snapshot = input.snapshot else {
            // Nothing has been learned yet, so the icon stays hollow, but the word is the one the user expects.
            return Presentation(glyph: .connecting, headline: "On", fix: nil, warnings: [])
        }

        // Warnings are what the popover may show; notes are for Diagnostics only.
        var warnings = [String]()
        var notes = [String]()
        if let port = snapshot.forwarder.port, port != Wire.macForwarderPort {
            notes.append("Port changed to \(port).")
        }
        if let iso = snapshot.phone?.signingExpiry, let expiry = SigningExpiry.date(fromISO: iso), let assessment = SigningExpiry.assess(expiry, now: now) {
            if assessment.level == .info { notes.append(assessment.text) } else { warnings.append(assessment.text) }
        }
        for warning in snapshot.warnings {
            switch warning.kind {
            case .hotspotBypass: warnings.append("\(Format.bytes(snapshot.lan.bypassedBytes)) bypassed Greed. Check hotspot.")
            case .hotspotActive, .lanNotArmed: notes.append(warning.message)
            }
        }
        if snapshot.phoneAtConnectionLimit { warnings.append("iPhone at its connection limit.") }
        if snapshot.usbSilent, snapshot.link == .lan {
            notes.append("USB silent. Using hotspot.")
        }
        if snapshot.state == .hotspotActive, !snapshot.warnings.contains(where: { $0.kind == .hotspotActive }) {
            notes.append("Hotspot on.")
        }

        if snapshot.forwarder.phase == .failed {
            return Presentation(
                glyph: .problem, headline: "Proxy stopped", fix: "Turn Greed off, then on.", warnings: warnings, notes: notes,
                modeLine: nil, consequence: nil
            )
        }

        let base = health(snapshot, rememberedExpiry: input.rememberedExpiry, now: now)
        let modeLine = Self.modeLine(input, snapshot: snapshot)
        var headline = base.headline
        var consequence: String?
        // The header says what the link says, also while a mode is being switched on; the button's spinner shows the switch.
        if base.glyph == .ready {
            // The mode is visible in the mode bar. A link is named only when it really is the LAN.
            headline = snapshot.link == .lan ? "On · Hotspot" : snapshot.isSimulator ? "On · Simulator" : "On"
        } else if base.glyph == .problem, input.mode.failPolicyMode != nil, input.switchingTo == nil {
            // Switching a mode on is not the phone going away, so no consequence is claimed meanwhile.
            consequence = input.killSwitch ? "Traffic paused until iPhone returns." : "Switching off in \(Int(KillSwitchPolicy.graceSeconds)) s."
        }
        return Presentation(
            glyph: base.glyph, headline: headline, fix: base.fix, warnings: warnings, notes: notes, modeLine: modeLine, consequence: consequence
        )
    }

    private static func modeLine(_ input: Input, snapshot: LinkSnapshot) -> String? {
        let port = snapshot.forwarder.port.map(String.init) ?? "?"
        switch input.mode {
        case .off: return nil
        case .direct: return "SOCKS proxy on 127.0.0.1:\(port)"
        case .systemProxy: return "System proxy: HTTP, HTTPS and SOCKS on 127.0.0.1:\(port)"
        case .fullTunnel:
            let interface = input.helperState?.tunnelInterface.map { " on \($0)" } ?? ""
            return "Full tunnel\(interface), through 127.0.0.1:\(port)"
        }
    }

    static func health(_ s: LinkSnapshot, rememberedExpiry: Date? = nil, now: Date = Date()) -> (glyph: Glyph, headline: String, fix: String?) {
        if s.state == .checking && !s.usbmuxReachable {
            return (.connecting, "On", nil)
        }
        if !s.usbmuxReachable {
            return (.problem, "USB service unreachable", "Replug the cable.")
        }
        if s.chosenDeviceMissing {
            return (.problem, "Chosen iPhone missing", "Pick another.")
        }
        if s.needsDeviceChoice {
            return (.problem, "Choose an iPhone", "Pick one.")
        }
        switch s.state {
        case .checking:
            return (.connecting, "On", nil)
        case .noDevice:
            return (.problem, "No iPhone", "Plug in and unlock.")
        case .lockedOrUntrusted:
            return (.problem, "iPhone locked", "Unlock it. Tap Trust if asked.")
        case .appNotListening:
            // An app whose signature ran out does not launch, so "open Greed" would not help.
            let expired = SigningExpiry.deadAppFix(remembered: rememberedExpiry, now: now)
            return (.problem, "Greed not running", expired ?? "Open it on the iPhone, tap Start.")
        case .phoneSuspended:
            // The probe's detail (for example an HTTP status) is in Diagnostics.
            return (.problem, "iPhone not answering", "Unlock it, open Greed.")
        case .offNetwork:
            // The Mac left the network the phone was reached on; the phone itself may be fine.
            return (.problem, "iPhone not on this network", "Join its hotspot or plug in.")
        case .noCellular:
            return (.problem, "No cellular on iPhone", "Turn it on in Settings.")
        case .hotspotActive, .ready:
            return (.ready, "Ready", nil)
        case .apiMismatch:
            return (.problem, "Versions differ", "Install the same build on both.")
        }
    }
}
