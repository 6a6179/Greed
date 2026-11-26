import Foundation
import GreedLink
import GreedProtocol

/// The four looks the menu bar icon can have.
enum Glyph: String, Equatable {
    case off, connecting, ready, problem

    var symbolName: String {
        switch self {
        case .off: "arrow.up.arrow.down.circle"
        case .connecting: "arrow.triangle.2.circlepath.circle"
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

    static func make(isOn: Bool, startError: String?, snapshot: LinkSnapshot?, now: Date = Date()) -> Presentation {
        if let startError {
            return Presentation(
                glyph: .problem, headline: "Cannot open the local proxy port",
                fix: startError, warnings: []
            )
        }
        guard isOn else {
            return Presentation(glyph: .off, headline: "Greed is off", fix: nil, warnings: [])
        }
        guard let snapshot else {
            return Presentation(glyph: .connecting, headline: "Starting", fix: nil, warnings: [])
        }

        var warnings = [String]()
        if let port = snapshot.forwarder.port, port != Wire.macForwarderPort {
            warnings.append("Port \(Wire.macForwarderPort) was busy, so the proxy listens on \(port).")
        }
        if let expiry = snapshot.phone?.signingExpiry, let warning = signingWarning(expiry, now: now) {
            warnings.append(warning)
        }

        let base = health(snapshot)
        if snapshot.forwarder.phase == .failed {
            return Presentation(
                glyph: .problem, headline: "The local proxy stopped listening",
                fix: snapshot.forwarder.lastError ?? "Turn Greed off and on again.", warnings: warnings
            )
        }
        if snapshot.state == .hotspotActive {
            warnings.append("Personal Hotspot is on, so the iPhone may route traffic over it.")
        }
        return Presentation(glyph: base.glyph, headline: base.headline, fix: base.fix, warnings: warnings)
    }

    private static func health(_ s: LinkSnapshot) -> (glyph: Glyph, headline: String, fix: String?) {
        if s.state == .checking && !s.usbmuxReachable {
            return (.connecting, "Looking for your iPhone", nil)
        }
        if !s.usbmuxReachable {
            return (
                .problem, "Cannot reach usbmuxd",
                "usbmuxd is the macOS service that talks to iPhones. Unplug and replug the cable, or restart the Mac."
            )
        }
        if s.needsDeviceChoice {
            return (.problem, "Choose an iPhone", "Several iPhones are attached. Pick one in the Device menu below.")
        }
        let target = s.isSimulator ? "simulator" : "iPhone"
        switch s.state {
        case .checking:
            return (.connecting, "Looking for your iPhone", nil)
        case .noDevice:
            return (.problem, "No iPhone found", "Plug the iPhone in with a USB cable and unlock it.")
        case .lockedOrUntrusted:
            return (.problem, "The iPhone will not talk", "Unlock the iPhone and tap Trust if it asks about this computer.")
        case .appNotListening:
            return (.problem, "Greed is not running on the iPhone", "Open Greed on the iPhone and tap Start.")
        case .phoneSuspended:
            return (.problem, "Greed on the iPhone is asleep", "Open Greed on the iPhone and keep it in front until a keep-alive layer is on.")
        case .noCellular:
            return (.problem, "The iPhone has no cellular data", "Turn on Cellular Data for Greed in the iPhone's Settings, under Cellular.")
        case .hotspotActive:
            return (.ready, "Ready: \(target) (USB)", nil)
        case .apiMismatch:
            return (.problem, "Mac and iPhone versions differ", "Install the same Greed build on both. \(s.detail ?? "")")
        case .ready:
            return (.ready, "Ready: \(target) (USB)", nil)
        }
    }

    /// Free developer signatures last seven days, and an expired app simply stops launching.
    static func signingWarning(_ iso: String, now: Date) -> String? {
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = plain.date(from: iso) ?? fractional.date(from: iso) else { return nil }
        let left = date.timeIntervalSince(now)
        if left <= 0 { return "The iPhone app's signature has expired. Re-sign and reinstall it." }
        if left < 48 * 3600 { return "The iPhone app's signature expires in \(Format.duration(left)). Re-sign it soon." }
        return nil
    }
}
