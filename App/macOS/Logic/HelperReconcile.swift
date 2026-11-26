import Foundation
import GreedHelperProtocol

/// Which mode a helper restore was about, judged from what it reports. A restore after a helper restart runs in a fresh
/// process that never held the tunnel, so it reports leftover keys it swept (`staleStateRemoved`) rather than a tunnel it
/// took down.
enum RestoredMode {
    static func infer(from report: RestoreReport) -> Mode? {
        let proxy = !report.proxyRestored.isEmpty || !report.proxyLeftAlone.isEmpty || !report.proxyMissing.isEmpty
        let tunnel = report.tunnelTornDown || !report.staleStateRemoved.isEmpty
        switch (proxy, tunnel) {
        case (true, false): return .systemProxy
        case (false, true): return .fullTunnel
        case (true, true), (false, false): return nil
        }
    }
}

/// What the app does when the Mac wakes while a helper mode is on.
enum WakeReconcile {
    /// What the app got when it asked the helper for its status.
    enum Answer: Equatable, Sendable {
        /// No connection, or the helper did not answer.
        case gone
        case state(HelperState)
    }

    enum Problem: Equatable, Sendable {
        case conflicts([ConflictReport])
        case verificationFailed(TunnelVerification?)
    }

    enum Action: Equatable, Sendable {
        case nothing
        /// Take the existing connection-lost path.
        case connectionLost
        /// Take the existing ended-by-helper path with the helper's own record.
        case endedByHelper(RestoreRecord?)
        /// The helper still says the tunnel is up but it is not carrying traffic: restore, and say why.
        case restoreAndWarn(Problem)
    }

    static func decide(mode: Mode, answer: Answer) -> Action {
        guard mode.needsHelper else { return .nothing }
        guard case .state(let state) = answer else { return .connectionLost }
        if state.mode == .off { return .endedByHelper(state.lastRestore) }
        guard mode == .fullTunnel, state.mode == .tunnel else { return .nothing }
        if !state.conflicts.isEmpty { return .restoreAndWarn(.conflicts(state.conflicts)) }
        if let verification = state.verification, !verification.ok { return .restoreAndWarn(.verificationFailed(verification)) }
        return .nothing
    }
}

extension WakeReconcile {
    /// How long the app waits before asking the helper a second time about a problem it found right after wake.
    static let recheckDelaySeconds = 3.0
    /// How long the app waits for the helper's answer after wake. A wedged helper must not hold up Off or a mode switch.
    static let statusTimeoutSeconds = 5.0

    /// What to do with a `connectionLost` decision once the status call has come back. The same failed call reports the
    /// loss on the client's event stream, and that handler can run first: it closes the client and puts the mode on Direct.
    enum LossPath: Equatable, Sendable {
        /// The client is still the app's: take the ordinary connection-lost path through it.
        case viaClient
        /// No usable client, and a helper mode is still shown: switch to Direct and say so.
        case announce
        /// The event stream got there first. Nothing is left to do, and a second notice would name the wrong mode.
        case alreadyHandled
    }

    static func lossPath(clientStillCurrent: Bool, modeNow: Mode) -> LossPath {
        if clientStillCurrent { return .viaClient }
        return modeNow.needsHelper ? .announce : .alreadyHandled
    }

    /// A teardown is only decided when a second look, after `recheck` has waited, still finds the problem: DNS or Wi-Fi
    /// renewals right after wake can show a conflict for a moment.
    static func decideConfirmed(mode: Mode, answer: Answer, recheck: () async -> Answer) async -> Action {
        let first = decide(mode: mode, answer: answer)
        guard case .restoreAndWarn = first else { return first }
        return decide(mode: mode, answer: await recheck())
    }
}

extension NoticeFactory {
    static func wakeProblem(_ problem: WakeReconcile.Problem, restoredCleanly: Bool) -> Notice {
        let what: String
        switch problem {
        case .conflicts(let list): what = list.map(\.detail).joined(separator: " ")
        case .verificationFailed(let v): what = verificationText(v)
        }
        let outcome = restoredCleanly
            ? "Greed took the tunnel down and put your network back."
            : "Greed tried to take the tunnel down, but the helper could not confirm that your network was put back."
        return Notice(
            id: "wake-problem", severity: restoredCleanly ? .warning : .error, title: "Full tunnel was switched off after wake",
            body: "After the Mac woke, the tunnel was not carrying your traffic. \(what) \(outcome)",
            actions: [.dismiss, .retry(.fullTunnel)]
        )
    }

    /// The restore the app asked for finished with errors, left a service alone, or could not be confirmed.
    static func restoreIncomplete(mode: Mode, problem: String, restoreCommand: String?) -> Notice {
        var actions: [NoticeAction] = [.dismiss]
        if let restoreCommand { actions.insert(.copy(label: "Copy restore command", text: restoreCommand), at: 0) }
        return Notice(id: "restore-incomplete", severity: .warning, title: "\(mode.title) may not be fully switched off", body: problem, actions: actions)
    }

    /// Switching modes takes the old one down before the new one starts, so a failed switch leaves the Mac on Direct.
    static func previousModeRemoved(_ previous: Mode) -> Notice {
        Notice(
            id: "previous-mode-removed", severity: .warning, title: "\(previous.title) was switched off",
            body: "Switching modes takes the old one down before the new one starts, so the Mac is on Direct now, whatever the kill switch says. Turn \(previous.title) on again if you want it.",
            actions: [.retry(previous), .dismiss])
    }

    /// With the kill switch off a long-unavailable phone gets the Mac its normal network back. It only says so when the
    /// helper confirmed the restore; otherwise the "may not be fully switched off" notice is the one to believe.
    static func killSwitchOff(was: Mode, restoredCleanly: Bool) -> Notice {
        let outcome = restoredCleanly
            ? "so Greed gave the Mac its normal network back. Traffic now bypasses the iPhone."
            : "so Greed switched \(was.title) off, but the helper could not confirm that your network settings were put back (see the other notice)."
        return Notice(
            id: "kill-switch-off", severity: .warning, title: "\(was.title) switched off",
            body: "The iPhone was unavailable for \(Int(KillSwitchPolicy.graceSeconds)) seconds and the kill switch is off, \(outcome)",
            actions: [.dismiss, .retry(was)])
    }

    /// The text of the failed-uninstall message. The helper's own refusal already ends with the Terminal way out, so it
    /// is not repeated here.
    static func uninstallRefused(_ why: String) -> String {
        "The helper said: \(why). Close System Settings and try again."
    }
}

/// Small decisions the app's model makes while a switch or a restart is in flight.
enum ModeTransitions {
    /// A lost helper connection is reported unless the app is in the middle of switching a mode on and was not using the
    /// helper: then the failed switch reports itself, and Direct has not stopped.
    static func reportsConnectionLoss(was: Mode, switching: Bool) -> Bool { !(switching && !was.needsHelper) }

    /// The LAN-fallback setting restarts the link. Decided when the queued job runs, not when it was asked.
    struct Restart: Equatable, Sendable {
        /// Tell the user a helper mode was switched off by the restart.
        var announceRemoved: Mode?
    }

    static func restart(modeWhenRun: Mode) -> Restart? {
        guard modeWhenRun != .off else { return nil }
        return Restart(announceRemoved: modeWhenRun.needsHelper ? modeWhenRun : nil)
    }
}
