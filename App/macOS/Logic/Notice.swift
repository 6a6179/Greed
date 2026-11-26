import Foundation
import GreedHelperProtocol
import GreedLink

enum NoticeAction: Equatable, Sendable {
    case dismiss
    case installHelper
    case updateHelper
    case openHelperWindow
    case restoreStaleProxy
    case copy(label: String, text: String)
    case switchTo(Mode)
    case retry(Mode)

    var title: String {
        switch self {
        case .dismiss: "Dismiss"
        case .installHelper: "Install helper…"
        case .updateHelper: "Update helper…"
        case .openHelperWindow: "Helper…"
        case .restoreStaleProxy: "Restore settings"
        case .copy(let label, _): label
        case .switchTo(let mode): "Switch to \(mode.title)"
        case .retry(let mode): "Try \(mode.title) again"
        }
    }
}

/// A banner in the menu: something happened that the user needs to know about, with what to do next.
struct Notice: Identifiable, Equatable, Sendable {
    enum Severity: String, Sendable { case info, warning, error }

    var id: String
    var severity: Severity
    var title: String
    var body: String
    var actions: [NoticeAction]
}

enum NoticeFactory {
    /// The title and body of a notice on one line. This is the private part of a log entry and what the recent-problems
    /// list keeps: the text can name network services, VPN programs and interfaces, which users name after themselves,
    /// so only the notice id and severity may be written to the unified log as public.
    static func logDetail(for notice: Notice) -> String {
        [notice.title, notice.body].map(ProblemList.oneLine).joined(separator: ": ")
    }

    /// The line the recent-problems list keeps for a notice: the id, then `logDetail`.
    static func logLine(for notice: Notice) -> String {
        "notice \(notice.id): \(logDetail(for: notice))"
    }

    /// A short word for a failure of the helper connection, safe to write as public: the helper's own error code, or
    /// the kind of connection failure. The description of the error is not safe, see `logDetail`.
    static func failureCode(_ error: HelperClientError) -> String {
        switch error {
        case .helper(let body): body.code.rawValue
        case .unreachable: "unreachable"
        case .notConnected: "not-connected"
        case .disconnected: "disconnected"
        case .timeout: "timeout"
        case .protocolViolation: "protocol-violation"
        case .versionMismatch: "version-mismatch"
        }
    }

    // MARK: Helper-initiated restores

    /// The helper put the Mac's network back on its own. Says why and what it did, in plain words.
    /// - Parameter mode: the mode that was on, or nil when the record alone does not say (see `RestoredMode`).
    static func restoredByHelper(_ record: RestoreRecord?, mode: Mode?) -> Notice {
        guard let record else {
            return Notice(
                id: "restored", severity: .warning, title: mode.map { "\($0.title) stopped" } ?? "Greed's network settings were switched off",
                body: "The helper switched it off and put your network back. It kept no record of why.", actions: [.dismiss]
            )
        }
        return Notice(
            id: "restored", severity: record.reason.isAutomatic ? .warning : .info,
            title: mode.map { "\($0.title) was switched off" } ?? "Network settings were restored",
            body: restoreSummary(record), actions: [.dismiss]
        )
    }

    static func connectionLost(_ reason: String, record: RestoreRecord?, mode: Mode) -> Notice {
        var body = "Greed lost its connection to the helper (\(reason)). The helper restores your network when that happens, so traffic now uses whatever network the Mac has."
        if let record { body += " " + restoreSummary(record) }
        return Notice(id: "connection-lost", severity: .warning, title: "\(mode.title) stopped", body: body, actions: [.dismiss, .retry(mode)])
    }

    static func restoreSummary(_ record: RestoreRecord) -> String {
        var parts = [reasonText(record.reason)]
        let report = record.report
        if !report.proxyRestored.isEmpty {
            parts.append("Proxy settings put back on \(names(report.proxyRestored)).")
        }
        if !report.proxyLeftAlone.isEmpty {
            parts.append("You changed the proxy settings of \(names(report.proxyLeftAlone)) after Greed set them, so Greed left them as they are.")
        }
        if !report.proxyMissing.isEmpty {
            parts.append("\(names(report.proxyMissing)) no longer exists, so there was nothing to put back.")
        }
        if report.tunnelTornDown { parts.append("The tunnel was taken down.") }
        if !report.staleStateRemoved.isEmpty { parts.append("Removed \(report.staleStateRemoved.count) leftover network entries.") }
        if !report.errors.isEmpty { parts.append("Problems: \(report.errors.joined(separator: "; ")).") }
        return parts.joined(separator: " ")
    }

    static func reasonText(_ reason: RestoreReason) -> String {
        switch reason {
        case .clientDisconnected: "The helper saw Greed's connection close, so it restored your network."
        case .pingTimeout: "Greed stopped answering the helper for \(Int(HelperProtocolInfo.pingTimeoutSeconds)) seconds, so the helper restored your network."
        case .engineExited: "The tunnel engine exited, so the helper took the tunnel down."
        case .sigterm: "The helper was asked to stop and restored your network first."
        case .portOwnershipLost: "Something other than Greed took the local proxy port, so the helper restored your network instead of sending traffic to it."
        case .bootRecovery: "When the helper started it found proxy settings Greed had left behind and put them back."
        case .requested: "Restored at your request."
        case .startFailed: "Switching on failed part-way and was rolled back."
        }
    }

    private static func names(_ services: [ServiceRef]) -> String {
        services.map(\.name).sorted().joined(separator: ", ")
    }

    // MARK: Errors from enable and up

    static func failed(_ error: HelperClientError, mode: Mode) -> Notice {
        switch error {
        case .helper(let body): return failed(body, mode: mode)
        case .unreachable(let why):
            return Notice(
                id: "mode-failed", severity: .error, title: "Cannot reach the helper",
                body: "\(why). The helper is a root service started by launchd; if it was just installed, it may need a moment. If it is not installed, install it.",
                actions: [.openHelperWindow, .dismiss]
            )
        case .versionMismatch(let helper, let client):
            return Notice(
                id: "mode-failed", severity: .error, title: "Helper version mismatch",
                body: "The helper is version \(helper) and this app speaks \(client). Update the helper.", actions: [.updateHelper, .dismiss]
            )
        case .timeout, .disconnected, .notConnected, .protocolViolation:
            return Notice(
                id: "mode-failed", severity: .error, title: "\(mode.title) did not start", body: "\(error)",
                actions: [.retry(mode), .dismiss]
            )
        }
    }

    static func failed(_ body: HelperErrorBody, mode: Mode) -> Notice {
        switch body.code {
        case .conflict:
            let list = (body.conflicts ?? []).map(\.detail)
            return Notice(
                id: "conflict", severity: .error, title: "Something else is in the way of the \(mode.title.lowercased())",
                body: (list.isEmpty ? [body.message] : list).joined(separator: " ") + " Greed has not changed anything.",
                actions: mode == .fullTunnel ? [.switchTo(.systemProxy), .dismiss] : [.dismiss]
            )
        case .verifyFailed:
            return Notice(
                id: "verify-failed", severity: .error, title: "The tunnel came up but does not work",
                body: verificationText(body.verification) + " Greed took it down again, so your network is as it was.",
                actions: [.retry(mode), .dismiss]
            )
        case .noPrimaryService:
            return Notice(
                id: "no-primary", severity: .error, title: "System proxy needs a Mac network",
                body: "This Mac has no active network connection to put a proxy on. Switch to Full tunnel?", actions: [.switchTo(.fullTunnel), .dismiss]
            )
        case .portNotOwned:
            return Notice(
                id: "port-not-owned", severity: .error, title: "The local proxy port is not Greed's",
                body: "The helper found another program listening where Greed's proxy should be, and refused to point your network at it. Quit that program, then try again.",
                actions: [.retry(mode), .dismiss]
            )
        case .busy:
            return Notice(
                id: "busy", severity: .error, title: "The helper is busy",
                body: "Another Greed session (for example greedctl) is connected to the helper. Only one at a time is allowed.", actions: [.retry(mode), .dismiss]
            )
        case .unauthorized:
            return Notice(
                id: "unauthorized", severity: .error, title: "The helper does not accept this user",
                body: "The helper was installed for another user account. Install it again from this account.", actions: [.installHelper, .dismiss]
            )
        case .versionMismatch, .helloRequired:
            return Notice(
                id: "mode-failed", severity: .error, title: "Helper version mismatch", body: body.message, actions: [.updateHelper, .dismiss]
            )
        case .wrongMode, .noServices, .backendFailure, .internalError, .badFrame, .frameTooLarge, .badRequest, .unknownVerb, .badParams:
            return Notice(
                id: "mode-failed", severity: .error, title: "\(mode.title) did not start", body: body.message,
                actions: [.retry(mode), .dismiss]
            )
        }
    }

    static func verificationText(_ v: TunnelVerification?) -> String {
        guard let v else { return "The helper's own checks failed." }
        var failed: [String] = []
        if !v.primaryServiceIsGreed { failed.append("macOS did not make Greed's service the primary one") }
        if !v.firstResolverIsGreed { failed.append("DNS lookups do not go to Greed's resolver first") }
        if !v.publicRouteUsesTunnel { failed.append("a public address is not routed through the tunnel") }
        return failed.isEmpty ? "The helper's own checks failed." : "Failed: " + failed.joined(separator: "; ") + "."
    }

    // MARK: Live conflicts while a mode is up

    static func liveConflict(_ conflicts: [ConflictReport]) -> Notice? {
        guard !conflicts.isEmpty else { return nil }
        return Notice(
            id: "live-conflict", severity: .error, title: "Something is overriding Greed's network setup",
            body: conflicts.map(\.detail).joined(separator: " ") + " Traffic may not be going through the iPhone.",
            actions: [.dismiss]
        )
    }

    static func liveVerification(_ v: TunnelVerification?) -> Notice? {
        guard let v, !v.ok else { return nil }
        return Notice(
            id: "live-verify", severity: .error, title: "The tunnel is not carrying your traffic",
            body: verificationText(v), actions: [.dismiss]
        )
    }

    // MARK: Leftovers and helper state

    /// - Parameters:
    ///   - liveForwarderPort: the port Greed's own forwarder is listening on right now. A setting that points at it is not
    ///     stale (Direct and Full tunnel keep a live forwarder), so it is never reported.
    ///   - helperBusy: the app's own session holds the helper, which serves one client at a time, so the one-click restore
    ///     would be refused as "busy".
    static func staleProxy(_ all: [StaleProxy], helperUsable: Bool, command: String?, liveForwarderPort: Int? = nil, helperBusy: Bool = false) -> Notice? {
        let stale = all.filter { $0.port != liveForwarderPort }
        guard let first = stale.first else { return nil }
        let where_ = stale.map { "\($0.serviceName) (\($0.protocols.joined(separator: ", ")))" }.joined(separator: "; ")
        let canRestoreHere = helperUsable && !helperBusy
        var actions: [NoticeAction] = canRestoreHere ? [.restoreStaleProxy] : []
        if let command { actions.append(.copy(label: "Copy restore command", text: command)) }
        actions.append(.dismiss)
        return Notice(
            id: "stale-proxy", severity: .warning, title: "A proxy setting still points at Greed",
            body: "\(where_) sends traffic to 127.0.0.1:\(first.port), but Greed is not proxying the system. Anything using that setting fails until it is cleared."
                + (canRestoreHere ? "" : helperUsable
                    ? " Greed is using the helper right now: turn Greed off, then restore this, or use the terminal command that asks for your password."
                    : " The helper is not available, so restoring takes a terminal command that asks for your password."),
            actions: actions
        )
    }

    static func helperProblem(_ setup: HelperSetup) -> Notice? {
        switch setup {
        case .outdated(let v):
            Notice(
                id: "helper-outdated", severity: .warning, title: "The helper is out of date",
                body: "Installed helper is version \(v); this app needs \(HelperProtocolInfo.version). System proxy and Full tunnel stay off until it is updated.",
                actions: [.updateHelper, .dismiss]
            )
        case .orphaned(let why):
            Notice(
                id: "helper-orphaned", severity: .warning, title: "Part of a Greed helper is left on this Mac",
                body: "\(why.prefix(1).uppercased() + why.dropFirst()). Deleting Greed.app does not remove the helper. Install again to repair it, or uninstall it.",
                actions: [.openHelperWindow, .dismiss]
            )
        case .notInstalled, .installed, .devOverride:
            nil
        }
    }

    static func devHelper(path: String) -> Notice {
        Notice(
            id: "dev-helper", severity: .info, title: "Using a development helper",
            body: "GREED_HELPER_SOCKET points at \(path). It records what it would do and changes nothing on this Mac.", actions: []
        )
    }
}

/// What the menu shows about what happens when something goes wrong. Straight from the helper's own table.
enum FailPolicyText {
    static func lines(for mode: Mode) -> [String] {
        guard let m = mode.failPolicyMode else { return [] }
        let events: [(FailPolicy.Event, String)] = [
            (.phoneUnavailable, "iPhone unavailable"), (.appQuit, "You quit Greed"), (.appCrash, "Greed crashes"),
            (.helperCrash, "The helper dies"), (.macSleep, "Mac sleeps"),
        ]
        return events.compactMap { event, label in FailPolicy.entry(m, event).map { "\(label): \($0.text)" } }
    }

    static var killSwitchNote: String { FailPolicy.killSwitchNote }
}
