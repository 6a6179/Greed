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
            let why = mode == .systemProxy
                ? "System proxy changes your network settings, which takes the Greed helper. It is not installed."
                : "Full tunnel creates a network interface and routes, which takes the Greed helper. It is not installed."
            return .unavailable(reason: why, action: context.bundleHasHelperFiles ? .installHelper : nil)
        case .outdated(let version):
            return .unavailable(
                reason: "The installed helper is version \(version) but this app speaks \(HelperProtocolInfo.version). Update it first.",
                action: context.bundleHasHelperFiles ? .updateHelper : nil
            )
        case .orphaned(let why):
            return .unavailable(
                reason: "A half-installed helper is on this Mac (\(why)). Repair it by installing again, or remove it.",
                action: context.bundleHasHelperFiles ? .repairHelper : nil
            )
        case .installed:
            break
        }
        if !context.helperCompatible {
            return .unavailable(
                reason: "The running helper speaks a different protocol version than this app. Update the helper.",
                action: context.bundleHasHelperFiles ? .updateHelper : nil
            )
        }

        // With a development helper the Mac facts describe the real Mac, not the one the helper pretends to manage.
        if !isDev(context.helper) {
            if mode == .systemProxy, !context.mac.hasPrimaryService {
                return .unavailable(reason: "System proxy needs a Mac network. Switch to Full tunnel?", action: .switchTo(.fullTunnel))
            }
            if mode == .fullTunnel, let conflict = context.mac.conflicts.first {
                return .unavailable(reason: "Full tunnel cannot work right now. \(conflict.detail)", action: .switchTo(.systemProxy))
            }
        }

        if case .notServing(let headline, let fix) = context.phone {
            let tail = fix.map { " \($0)" } ?? ""
            return .unavailable(reason: "\(headline).\(tail) Turning this on now would cut the Mac off from the network.", action: nil)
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

/// Tunnel and system proxy fail closed while Greed runs, which is the safe default. A user who prefers an open network
/// can turn the kill switch off, and the app then disconnects after a grace period.
enum KillSwitchPolicy {
    static let graceSeconds: Double = 20

    static func shouldDisconnect(killSwitchOn: Bool, phoneUnavailableSince: Date?, now: Date) -> Bool {
        guard !killSwitchOn, let since = phoneUnavailableSince else { return false }
        return now.timeIntervalSince(since) >= graceSeconds
    }
}
