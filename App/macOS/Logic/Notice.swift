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
        case .installHelper: "Install…"
        case .updateHelper: "Update…"
        case .openHelperWindow: "Helper…"
        case .restoreStaleProxy: "Restore"
        case .copy(let label, _): label
        case .switchTo(let mode): "Use \(mode.shortTitle)"
        case .retry: "Retry"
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
                id: "restored", severity: .warning, title: mode.map { "\($0.shortTitle) stopped" } ?? "Greed switched off",
                body: "Network restored. Reason unknown.", actions: [.dismiss]
            )
        }
        return Notice(
            id: "restored", severity: record.reason.isAutomatic ? .warning : .info,
            title: mode.map { "\($0.shortTitle) stopped" } ?? "Network restored",
            body: restoreSummary(record), actions: [.dismiss]
        )
    }

    static func connectionLost(_ reason: String, record: RestoreRecord?, mode: Mode) -> Notice {
        var body = record == nil ? "Helper connection lost (\(reason)). Restore unconfirmed." : "Helper connection lost."
        if let record { body += " " + restoreSummary(record) }
        return Notice(id: "connection-lost", severity: .warning, title: "\(mode.shortTitle) stopped", body: body, actions: [.dismiss, .retry(mode)])
    }

    static func restoreSummary(_ record: RestoreRecord) -> String {
        let report = record.report
        var parts = [reasonText(record.reason)]
        parts.append(report.errors.isEmpty ? "Network restored." : "Restore incomplete.")
        if !report.proxyRestored.isEmpty { parts.append("Proxy restored: \(names(report.proxyRestored)).") }
        if !report.proxyLeftAlone.isEmpty { parts.append("Left alone (you changed it): \(names(report.proxyLeftAlone)).") }
        if !report.proxyMissing.isEmpty { parts.append("Gone: \(names(report.proxyMissing)).") }
        if report.tunnelTornDown { parts.append("Tunnel down.") }
        if !report.staleStateRemoved.isEmpty {
            let count = report.staleStateRemoved.count
            parts.append("Cleared \(count) \(count == 1 ? "entry" : "entries").")
        }
        if !report.errors.isEmpty { parts.append("Problems: \(report.errors.joined(separator: "; ")).") }
        return parts.joined(separator: " ")
    }

    static func reasonText(_ reason: RestoreReason) -> String {
        switch reason {
        case .clientDisconnected: "Greed disconnected."
        case .pingTimeout: "Greed unresponsive \(Int(HelperProtocolInfo.pingTimeoutSeconds)) s."
        case .engineExited: "Tunnel engine exited."
        case .sigterm: "Helper stopped."
        case .portOwnershipLost: "Proxy port taken."
        case .bootRecovery: "Leftover settings cleared."
        case .requested: "Restored."
        case .startFailed: "Start failed, rolled back."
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
                id: "mode-failed", severity: .error, title: "Helper unreachable",
                body: "\(why).",
                actions: [.openHelperWindow, .dismiss]
            )
        case .versionMismatch(let helper, let client):
            return Notice(
                id: "mode-failed", severity: .error, title: "Helper out of date",
                body: "Helper v\(helper), app v\(client).", actions: [.updateHelper, .dismiss]
            )
        case .timeout, .disconnected, .notConnected, .protocolViolation:
            return Notice(
                id: "mode-failed", severity: .error, title: "\(mode.shortTitle) did not start", body: "\(error)",
                actions: [.retry(mode), .dismiss]
            )
        }
    }

    static func failed(_ body: HelperErrorBody, mode: Mode) -> Notice {
        switch body.code {
        case .conflict:
            let list = (body.conflicts ?? []).map(\.detail)
            return Notice(
                id: "conflict", severity: .error, title: "\(mode.shortTitle) blocked",
                body: (list.isEmpty ? [body.message] : list).joined(separator: " ") + " Nothing changed.",
                actions: mode == .fullTunnel ? [.switchTo(.systemProxy), .dismiss] : [.dismiss]
            )
        case .verifyFailed:
            return Notice(
                id: "verify-failed", severity: .error, title: "Tunnel failed its check",
                body: "Taken down. " + verificationText(body.verification),
                actions: [.retry(mode), .dismiss]
            )
        case .noPrimaryService:
            return Notice(
                id: "no-primary", severity: .error, title: "No Mac network",
                body: "Use Tunnel?", actions: [.switchTo(.fullTunnel), .dismiss]
            )
        case .portNotOwned:
            return Notice(
                id: "port-not-owned", severity: .error, title: "Proxy port taken",
                body: "Another program holds it. Quit it, retry.",
                actions: [.retry(mode), .dismiss]
            )
        case .busy:
            return Notice(
                id: "busy", severity: .error, title: "Helper busy",
                body: "Another client is connected.", actions: [.retry(mode), .dismiss]
            )
        case .unauthorized:
            return Notice(
                id: "unauthorized", severity: .error, title: "Helper is for another user",
                body: "Install it again from this account.", actions: [.installHelper, .dismiss]
            )
        case .versionMismatch, .helloRequired:
            return Notice(
                id: "mode-failed", severity: .error, title: "Helper out of date", body: body.message, actions: [.updateHelper, .dismiss]
            )
        case .wrongMode, .noServices, .backendFailure, .internalError, .badFrame, .frameTooLarge, .badRequest, .unknownVerb, .badParams:
            return Notice(
                id: "mode-failed", severity: .error, title: "\(mode.shortTitle) did not start", body: body.message,
                actions: [.retry(mode), .dismiss]
            )
        }
    }

    static func verificationText(_ v: TunnelVerification?) -> String {
        guard let v else { return "Checks failed." }
        var failed: [String] = []
        if !v.primaryServiceIsGreed { failed.append("primary service") }
        if !v.firstResolverIsGreed { failed.append("DNS") }
        if !v.publicRouteUsesTunnel { failed.append("public route") }
        return failed.isEmpty ? "Checks failed." : "Failed: " + failed.joined(separator: ", ") + "."
    }

    // MARK: Live conflicts while a mode is up

    static func liveConflict(_ conflicts: [ConflictReport]) -> Notice? {
        guard !conflicts.isEmpty else { return nil }
        return Notice(
            id: "live-conflict", severity: .error, title: "Something overrides Greed",
            body: conflicts.map(\.detail).joined(separator: " ") + " Traffic may bypass the iPhone.",
            actions: [.dismiss]
        )
    }

    static func liveVerification(_ v: TunnelVerification?) -> Notice? {
        guard let v, !v.ok else { return nil }
        return Notice(
            id: "live-verify", severity: .error, title: "Tunnel not carrying traffic",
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
        if let command { actions.append(.copy(label: "Copy command", text: command)) }
        actions.append(.dismiss)
        return Notice(
            id: "stale-proxy", severity: .warning, title: "Stale proxy setting",
            body: "\(where_) points at port \(first.port). Apps using it fail."
                + (canRestoreHere ? "" : helperUsable ? " Turn Greed off first." : " Use the Terminal command."),
            actions: actions
        )
    }

    static func helperProblem(_ setup: HelperSetup) -> Notice? {
        switch setup {
        case .outdated(let v):
            Notice(
                id: "helper-outdated", severity: .warning, title: "Helper out of date",
                body: "v\(v), need v\(HelperProtocolInfo.version).",
                actions: [.updateHelper, .dismiss]
            )
        case .orphaned(let why):
            Notice(
                id: "helper-orphaned", severity: .warning, title: "Helper half-installed",
                body: "\(why.prefix(1).uppercased() + why.dropFirst()). Repair or remove it.",
                actions: [.openHelperWindow, .dismiss]
            )
        case .notInstalled, .installed, .devOverride:
            nil
        }
    }

    static func devHelper(path: String) -> Notice {
        Notice(
            id: "dev-helper", severity: .info, title: "Dev helper (dry run)",
            body: "Changes nothing on this Mac. Socket: \(path).", actions: []
        )
    }
}

/// What the Helper window says about what happens when something goes wrong. Short fixed lines, one per event of the
/// helper's own `FailPolicy.table`; the table's longer text stays with the helper and greedctl.
enum FailPolicyText {
    static func lines(for mode: Mode) -> [String] {
        guard let m = mode.failPolicyMode else { return [] }
        var out = FailPolicy.Event.allCases.compactMap { event in FailPolicy.entry(m, event).map { _ in line(m, event) } }
        out.append("Kill switch off: normal network after \(Int(KillSwitchPolicy.graceSeconds)) s.")
        return out
    }

    /// The short line for one row of the table.
    static func line(_ mode: FailPolicy.Mode, _ event: FailPolicy.Event) -> String {
        switch (mode, event) {
        case (.tunnel, .phoneUnavailable): "iPhone gone: traffic stops."
        case (.proxy, .phoneUnavailable): "iPhone gone: apps fail until it returns."
        case (_, .appQuit): "You quit Greed: network restored."
        case (_, .appCrash): "Greed crashes: network restored."
        case (.tunnel, .helperCrash): "Helper dies: tunnel removed."
        case (.proxy, .helperCrash): "Helper dies: settings stay until it restarts."
        case (.tunnel, .macSleep): "Mac sleeps: tunnel stays."
        case (.proxy, .macSleep): "Mac sleeps: settings stay."
        }
    }

    static let killSwitchNote = "Kill switch holds only while Greed runs. If it dies, normal network returns."
}
