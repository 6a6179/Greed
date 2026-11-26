import Foundation
import GreedHelperProtocol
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
    }

    static func make(_ input: Input, now: Date = Date()) -> Presentation {
        if let startError = input.startError {
            return Presentation(
                glyph: .problem, headline: "Cannot open the local proxy port",
                fix: startError, warnings: []
            )
        }
        guard input.mode != .off else {
            return Presentation(glyph: .off, headline: "Greed is off", fix: nil, warnings: [])
        }
        guard let snapshot = input.snapshot else {
            return Presentation(glyph: .connecting, headline: "Starting", fix: nil, warnings: [])
        }

        var warnings = [String]()
        if let port = snapshot.forwarder.port, port != Wire.macForwarderPort {
            warnings.append("Port \(Wire.macForwarderPort) was busy, so the proxy listens on \(port).")
        }
        if let expiry = snapshot.phone?.signingExpiry, let warning = signingWarning(expiry, now: now) {
            warnings.append(warning)
        }
        warnings.append(contentsOf: snapshot.warnings.map(\.message))
        if snapshot.state == .hotspotActive, !snapshot.warnings.contains(where: { $0.kind == .hotspotActive }) {
            warnings.append("Personal Hotspot is on, so the iPhone may route traffic over it.")
        }

        if snapshot.forwarder.phase == .failed {
            return Presentation(
                glyph: .problem, headline: "The local proxy stopped listening",
                fix: snapshot.forwarder.lastError ?? "Turn Greed off and on again.", warnings: warnings,
                modeLine: nil, consequence: nil
            )
        }

        let base = health(snapshot)
        let modeLine = Self.modeLine(input, snapshot: snapshot)
        var headline = base.headline
        var glyph = base.glyph
        var consequence: String?
        if let target = input.switchingTo {
            headline = "Switching on \(target.title.lowercased())"
            glyph = .connecting
        } else if let policy = input.mode.failPolicyMode {
            if base.glyph == .ready {
                headline = "\(input.mode.title) on: \(base.headline.replacingOccurrences(of: "Ready: ", with: ""))"
            } else if base.glyph == .problem {
                consequence = FailPolicy.entry(policy, .phoneUnavailable)?.text
            }
        }
        return Presentation(
            glyph: glyph, headline: headline, fix: base.fix, warnings: warnings, modeLine: modeLine, consequence: consequence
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

    static func health(_ s: LinkSnapshot) -> (glyph: Glyph, headline: String, fix: String?) {
        if s.state == .checking && !s.usbmuxReachable {
            return (.connecting, "Looking for your iPhone", nil)
        }
        if !s.usbmuxReachable {
            return (
                .problem, "Cannot reach usbmuxd",
                "usbmuxd is the macOS service that talks to iPhones. Unplug and replug the cable, or restart the Mac."
            )
        }
        if s.chosenDeviceMissing {
            return (.problem, "The iPhone you chose is not attached", "Another iPhone is attached. Pick Automatic or that iPhone in the Device menu below.")
        }
        if s.needsDeviceChoice {
            return (.problem, "Choose an iPhone", "Several iPhones are attached. Pick one in the Device menu below.")
        }
        let target = s.isSimulator ? "simulator" : "iPhone"
        let via = s.link == .lan ? "LAN" : "USB"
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
            return (.ready, "Ready: \(target) (\(via))", nil)
        case .apiMismatch:
            return (.problem, "Mac and iPhone versions differ", "Install the same Greed build on both. \(s.detail ?? "")")
        case .ready:
            return (.ready, "Ready: \(target) (\(via))", nil)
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
