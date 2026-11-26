import Foundation
import GreedHelperProtocol
import GreedLink
import GreedProtocol

/// How Greed carries the Mac's traffic. `off` closes the local proxy too; `direct` only listens on 127.0.0.1.
enum Mode: String, CaseIterable, Equatable, Sendable {
    case off, direct, systemProxy, fullTunnel

    var title: String {
        switch self {
        case .off: "Off"
        case .direct: "Direct (SOCKS proxy)"
        case .systemProxy: "System proxy"
        case .fullTunnel: "Full tunnel"
        }
    }

    /// The word on a mode button. `title` is the full name, which notice titles and accessibility labels use.
    var shortTitle: String {
        switch self {
        case .off: "Off"
        case .direct: "Direct"
        case .systemProxy: "System"
        case .fullTunnel: "Tunnel"
        }
    }

    /// Modes that change the Mac's network and so need the root helper.
    var needsHelper: Bool { self == .systemProxy || self == .fullTunnel }

    var failPolicyMode: FailPolicy.Mode? {
        switch self {
        case .systemProxy: .proxy
        case .fullTunnel: .tunnel
        case .off, .direct: nil
        }
    }

    /// Values accepted by `-greed.mode`, which scripted runs use.
    init?(argument: String) {
        switch argument.lowercased() {
        case "off": self = .off
        case "direct": self = .direct
        case "proxy", "system-proxy": self = .systemProxy
        case "tunnel", "full-tunnel": self = .fullTunnel
        default: return nil
        }
    }
}

/// Where the helper stands, from the files launchd's installer leaves and, once connected, from its own `hello`.
enum HelperSetup: Equatable, Sendable {
    /// `GREED_HELPER_SOCKET` points at a dry-run helper. Nothing is installed and nothing real can change.
    case devOverride(path: String)
    case notInstalled
    case installed(version: String)
    case outdated(version: String)
    case orphaned(String)

    init(_ detected: HelperInstallation) {
        switch detected {
        case .notInstalled: self = .notInstalled
        case .installed(let v): self = .installed(version: v)
        case .outdated(let v): self = .outdated(version: v)
        case .orphaned(let why): self = .orphaned(why)
        }
    }

    /// The root helper is there and speaks this app's version, as far as the files say.
    var isUsable: Bool {
        switch self {
        case .devOverride, .installed: true
        case .notInstalled, .outdated, .orphaned: false
        }
    }

    /// The short word for the Helper window and the menu. `summary` keeps the version, for Diagnostics.
    var status: String {
        switch self {
        case .devOverride: "Dev helper (dry run)"
        case .notInstalled: "Not installed"
        case .installed: "Installed"
        case .outdated: "Update needed"
        case .orphaned: "Half-installed"
        }
    }

    var summary: String {
        switch self {
        case .devOverride(let path): "Development helper (dry run) at \(path)"
        case .notInstalled: "Not installed"
        case .installed(let v): "Installed, version \(v)"
        case .outdated(let v): "Installed, version \(v) (this app needs \(HelperProtocolInfo.version))"
        case .orphaned(let why): "Left behind: \(why)"
        }
    }
}

/// What the Mac looks like right now, read without privileges. Nil fields mean "not read yet".
nonisolated struct MacFacts: Equatable, Sendable {
    var hasPrimaryService: Bool
    /// Another VPN or resolver that would stop the tunnel working.
    var conflicts: [ConflictReport]
    /// Proxy settings that point at Greed's local port.
    var staleProxies: [StaleProxy]

    static let unknown = MacFacts(hasPrimaryService: true, conflicts: [], staleProxies: [])
}

enum PhoneReadiness: Equatable, Sendable {
    /// Greed is not running yet, so nothing is known. Choosing a mode starts it and checks.
    case unknown
    case serving
    case notServing(headline: String, fix: String?)
}

enum SuggestedAction: Equatable, Sendable {
    case installHelper
    case updateHelper
    case repairHelper
    case switchTo(Mode)
}

enum Availability: Equatable, Sendable {
    case available
    case unavailable(reason: String, action: SuggestedAction?)

    var isAvailable: Bool { self == .available }
    var reason: String? { if case .unavailable(let r, _) = self { r } else { nil } }
    var action: SuggestedAction? { if case .unavailable(_, let a) = self { a } else { nil } }
}

struct ModeContext: Equatable, Sendable {
    var helper: HelperSetup
    /// False once a `hello` said the helper's major version differs.
    var helperCompatible: Bool
    /// The app bundle carries the helper files. A bare `xcodebuild` product does not.
    var bundleHasHelperFiles: Bool
    var mac: MacFacts
    var phone: PhoneReadiness
}

enum ModeRules {
    /// Why a mode cannot be switched on right now, or nil when it can. A mode that cannot work says so and, where the
    /// user can fix it, names the fix. The app never switches mode on its own account.
    static func availability(of mode: Mode, _ context: ModeContext) -> Availability {
        guard mode.needsHelper else { return .available }

        switch context.helper {
        case .devOverride:
            break
        case .notInstalled:
            return .unavailable(reason: "Needs helper", action: context.bundleHasHelperFiles ? .installHelper : nil)
        case .outdated:
            return .unavailable(reason: "Helper out of date", action: context.bundleHasHelperFiles ? .updateHelper : nil)
        case .orphaned:
            return .unavailable(reason: "Helper half-installed", action: context.bundleHasHelperFiles ? .repairHelper : nil)
        case .installed:
            break
        }
        if !context.helperCompatible {
            return .unavailable(
                reason: "Helper out of date",
                action: context.bundleHasHelperFiles ? .updateHelper : nil
            )
        }

        // With a development helper the Mac facts describe the real Mac, not the one the helper pretends to manage.
        if !isDev(context.helper) {
            if mode == .systemProxy, !context.mac.hasPrimaryService {
                return .unavailable(reason: "No Mac network", action: .switchTo(.fullTunnel))
            }
            if mode == .fullTunnel, let conflict = context.mac.conflicts.first {
                return .unavailable(reason: "Tunnel blocked: \(conflict.detail)", action: .switchTo(.systemProxy))
            }
        }

        if case .notServing(let headline, let fix) = context.phone {
            let tail = fix.map { " \($0)" } ?? ""
            return .unavailable(reason: "\(headline).\(tail)", action: nil)
        }
        return .available
    }

    private static func isDev(_ setup: HelperSetup) -> Bool {
        if case .devOverride = setup { true } else { false }
    }

    /// The phone has to be able to carry traffic before a system-wide mode is switched on, or the Mac loses its network
    /// at once. `hotspotActive` still serves; `noCellular` does not.
    static func readiness(of snapshot: LinkSnapshot?) -> PhoneReadiness {
        guard let snapshot else { return .unknown }
        let health = Presentation.health(snapshot)
        switch health.glyph {
        case .ready: return .serving
        case .connecting, .off: return .unknown
        case .problem: return .notServing(headline: health.headline, fix: health.fix)
        }
    }
}

/// The one line of advice the popover can give about the modes that cannot be switched on: the first unavailable one's
/// reason and fix.
struct ModeAdvice: Equatable, Sendable {
    var text: String
    var action: SuggestedAction?

    /// Nil when the header already says what is wrong (`glyph == .problem`) or both system-wide modes are available.
    static func make(system: Availability, tunnel: Availability, glyph: Glyph) -> ModeAdvice? {
        guard glyph != .problem else { return nil }
        for availability in [system, tunnel] {
            if case .unavailable(let reason, let action) = availability { return ModeAdvice(text: reason, action: action) }
        }
        return nil
    }
}

/// Tunnel and system proxy fail closed while Greed runs, which is the safe default. A user who prefers an open network
/// can turn the kill switch off, and the app then disconnects after a grace period.
enum KillSwitchPolicy {
    static let graceSeconds: Double = 20

    static func shouldDisconnect(killSwitchOn: Bool, phoneUnavailableSince: Date?, now: Date) -> Bool {
        guard !killSwitchOn, let since = phoneUnavailableSince else { return false }
        return now.timeIntervalSince(since) >= graceSeconds
    }
}
