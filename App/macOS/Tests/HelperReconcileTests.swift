import Foundation
import GreedHelperProtocol
import Testing

@Suite struct HelperReconcileTests {
    private func report(proxy: Bool = false, left: Bool = false, missing: Bool = false, tunnel: Bool = false, stale: Bool = false, errors: Bool = false) -> RestoreReport {
        var r = RestoreReport()
        if proxy { r.proxyRestored = [ServiceRef(id: "1", name: "Wi-Fi")] }
        if left { r.proxyLeftAlone = [ServiceRef(id: "2", name: "USB LAN")] }
        if missing { r.proxyMissing = [ServiceRef(id: "3", name: "Old")] }
        r.tunnelTornDown = tunnel
        if stale { r.staleStateRemoved = ["State:/Network/Service/x/DNS"] }
        if errors { r.errors = ["boom"] }
        return r
    }

    // MARK: Which mode a restore was about

    @Test func aBootTimeRecordWithOnlyStaleKeysIsNotCalledSystemProxy() {
        #expect(RestoredMode.infer(from: report(stale: true)) == .fullTunnel)
        let notice = NoticeFactory.restoredByHelper(
            RestoreRecord(reason: .bootRecovery, at: "2030-01-01T00:00:00Z", report: report(stale: true)), mode: RestoredMode.infer(from: report(stale: true)))
        #expect(notice.title == "Tunnel stopped")
        #expect(notice.body.contains("Cleared"))
    }

    @Test func proxyEntriesMeanSystemProxyAndAMixOrNothingIsNeutral() {
        #expect(RestoredMode.infer(from: report(proxy: true)) == .systemProxy)
        #expect(RestoredMode.infer(from: report(left: true)) == .systemProxy)
        #expect(RestoredMode.infer(from: report(missing: true)) == .systemProxy)
        #expect(RestoredMode.infer(from: report(tunnel: true)) == .fullTunnel)
        #expect(RestoredMode.infer(from: report(proxy: true, stale: true)) == nil)
        #expect(RestoredMode.infer(from: report(errors: true)) == nil)
        let neutral = NoticeFactory.restoredByHelper(RestoreRecord(reason: .bootRecovery, at: "", report: report(errors: true)), mode: nil)
        #expect(neutral.title == "Network restored")
        #expect(NoticeFactory.restoredByHelper(nil, mode: nil).title == "Greed switched off")
    }

    // MARK: After wake

    private func state(_ mode: HelperMode, conflicts: [ConflictReport] = [], verification: TunnelVerification? = nil, record: RestoreRecord? = nil) -> WakeReconcile.Answer {
        .state(HelperState(mode: mode, journal: JournalStatus(present: false, serviceCount: 0), conflicts: conflicts, lastRestore: record, verification: verification))
    }

    private let conflict = ConflictReport(kind: .foreignDefaultRoute, interface: "utun4", culprit: "Tailscale", detail: "Tailscale owns the default route on utun4.")
    private let good = TunnelVerification(primaryServiceIsGreed: true, firstResolverIsGreed: true, publicRouteUsesTunnel: true)
    private let bad = TunnelVerification(primaryServiceIsGreed: true, firstResolverIsGreed: false, publicRouteUsesTunnel: true)

    @Test func modesThatNeedNoHelperAreLeftAlone() {
        for mode in [Mode.off, .direct] {
            #expect(WakeReconcile.decide(mode: mode, answer: .gone) == .nothing)
            #expect(WakeReconcile.decide(mode: mode, answer: state(.off)) == .nothing)
        }
    }

    @Test func aHelperThatIsGoneIsAConnectionLoss() {
        #expect(WakeReconcile.decide(mode: .systemProxy, answer: .gone) == .connectionLost)
        #expect(WakeReconcile.decide(mode: .fullTunnel, answer: .gone) == .connectionLost)
    }

    @Test func aHelperThatReportsOffEndedTheModeItselfAndItsRecordIsPassedOn() {
        let record = RestoreRecord(reason: .clientDisconnected, at: "2030-01-01T00:00:00Z", report: report(proxy: true))
        #expect(WakeReconcile.decide(mode: .systemProxy, answer: state(.off, record: record)) == .endedByHelper(record))
        #expect(WakeReconcile.decide(mode: .fullTunnel, answer: state(.off)) == .endedByHelper(nil))
    }

    @Test func aHealthyModeIsLeftAlone() {
        #expect(WakeReconcile.decide(mode: .fullTunnel, answer: state(.tunnel, verification: good)) == .nothing)
        #expect(WakeReconcile.decide(mode: .fullTunnel, answer: state(.tunnel)) == .nothing)
        #expect(WakeReconcile.decide(mode: .systemProxy, answer: state(.proxy)) == .nothing)
        // Conflicts matter to a tunnel only; the proxy mode does not depend on routes.
        #expect(WakeReconcile.decide(mode: .systemProxy, answer: state(.proxy, conflicts: [conflict])) == .nothing)
    }

    @Test func aTunnelWithConflictsOrAFailedVerificationIsRestoredWithAReason() {
        #expect(WakeReconcile.decide(mode: .fullTunnel, answer: state(.tunnel, conflicts: [conflict], verification: good)) == .restoreAndWarn(.conflicts([conflict])))
        #expect(WakeReconcile.decide(mode: .fullTunnel, answer: state(.tunnel, verification: bad)) == .restoreAndWarn(.verificationFailed(bad)))
    }

    @Test func aProblemSeenRightAfterWakeNeedsASecondLookBeforeAnythingIsTornDown() async {
        let transient = state(.tunnel, conflicts: [conflict], verification: good)
        let calls = Counter()
        // The conflict was gone a moment later: leave the tunnel alone.
        let settled = await WakeReconcile.decideConfirmed(mode: .fullTunnel, answer: transient) {
            calls.bump(); return state(.tunnel, verification: good)
        }
        #expect(settled == .nothing)
        #expect(calls.value == 1)
        // Still there: restore, with the second look's own record.
        let stays = await WakeReconcile.decideConfirmed(mode: .fullTunnel, answer: transient) { transient }
        #expect(stays == .restoreAndWarn(.conflicts([conflict])))
        // The helper went away in between: that is a lost connection, not a conflict.
        let gone = await WakeReconcile.decideConfirmed(mode: .fullTunnel, answer: transient) { .gone }
        #expect(gone == .connectionLost)
        // A healthy first answer is not asked about twice.
        let healthy = await WakeReconcile.decideConfirmed(mode: .fullTunnel, answer: state(.tunnel, verification: good)) {
            calls.bump(); return transient
        }
        #expect(healthy == .nothing)
        #expect(calls.value == 1)
    }

    @Test func aLossTheEventStreamAlreadyHandledIsNotAnnouncedASecondTime() {
        // The failed status call also yields connectionLost on the client's stream. When that handler ran first the mode
        // is Direct and the client is gone; a second notice would be titled "Direct stopped".
        #expect(WakeReconcile.lossPath(clientStillCurrent: false, modeNow: .direct) == .alreadyHandled)
        #expect(WakeReconcile.lossPath(clientStillCurrent: false, modeNow: .off) == .alreadyHandled)
        // Nobody handled it yet: through the client when it is still the app's, otherwise announce it here.
        #expect(WakeReconcile.lossPath(clientStillCurrent: true, modeNow: .fullTunnel) == .viaClient)
        #expect(WakeReconcile.lossPath(clientStillCurrent: true, modeNow: .systemProxy) == .viaClient)
        #expect(WakeReconcile.lossPath(clientStillCurrent: false, modeNow: .systemProxy) == .announce)
        #expect(WakeReconcile.lossPath(clientStillCurrent: false, modeNow: .fullTunnel) == .announce)
    }

    @Test func theWakeNoticeSaysWhatWasWrongAndWhetherTheNetworkCameBack() {
        let ok = NoticeFactory.wakeProblem(.conflicts([conflict]), restoredCleanly: true)
        #expect(ok.title == "Tunnel off after wake")
        #expect(ok.body.contains("Tailscale owns the default route") && ok.body.hasSuffix("Network restored."))
        #expect(ok.severity == .warning)
        let notOK = NoticeFactory.wakeProblem(.verificationFailed(bad), restoredCleanly: false)
        #expect(notOK.body.contains("DNS") && notOK.body.hasSuffix("Restore unconfirmed."))
        #expect(notOK.severity == .error)
        #expect(notOK.actions.contains(.retry(.fullTunnel)))
    }

    // MARK: Notices that must not contradict each other

    @Test func theKillSwitchNoticeOnlyClaimsARestoreTheHelperConfirmed() {
        let clean = NoticeFactory.killSwitchOff(was: .systemProxy, restoredCleanly: true)
        #expect(clean.body == "iPhone gone 20 s. Normal network back; traffic bypasses the iPhone.")
        let unclean = NoticeFactory.killSwitchOff(was: .systemProxy, restoredCleanly: false)
        #expect(!unclean.body.contains("normal network back"))
        #expect(unclean.body == "iPhone gone 20 s. Switched off, but restore unconfirmed.")
        #expect(clean.id == unclean.id)
    }

    @Test func restoreIncompleteOffersTheCommandWhenThereIsOne() {
        let n = NoticeFactory.restoreIncomplete(mode: .fullTunnel, problem: "boom", restoreCommand: "sudo x 47080")
        #expect(n.id == "restore-incomplete" && n.title == "Tunnel may not be fully off")
        #expect(n.actions == [.copy(label: "Copy command", text: "sudo x 47080"), .dismiss])
        #expect(NoticeFactory.restoreIncomplete(mode: .fullTunnel, problem: "boom", restoreCommand: nil).actions == [.dismiss])
    }

    @Test func aFailedSwitchSaysThePreviousModeIsGone() {
        let n = NoticeFactory.previousModeRemoved(.systemProxy)
        #expect(n.id == "previous-mode-removed" && n.title == "System switched off")
        #expect(n.body == "Switching modes takes the old one down first. The Mac is on Direct.")
        #expect(n.actions == [.retry(.systemProxy), .dismiss])
    }

    @Test func theRefusedUninstallMessageDoesNotRepeatTheHelpersTerminalHint() {
        let helper = "your network settings could not be put back, so nothing was removed: boom. From Terminal: sudo sh scripts/uninstall-helper.sh --force"
        let text = NoticeFactory.uninstallRefused(helper)
        #expect(text.components(separatedBy: "uninstall-helper.sh --force").count - 1 == 1, "exactly once")
        #expect(text.contains("Close System Settings"))
    }

    // MARK: Decisions the model makes while something is in flight

    @Test func aLostConnectionDuringASwitchOnlyStaysQuietForDirect() {
        #expect(ModeTransitions.reportsConnectionLoss(was: .direct, switching: true) == false)
        #expect(ModeTransitions.reportsConnectionLoss(was: .off, switching: true) == false)
        #expect(ModeTransitions.reportsConnectionLoss(was: .systemProxy, switching: true))
        #expect(ModeTransitions.reportsConnectionLoss(was: .direct, switching: false))
        #expect(ModeTransitions.reportsConnectionLoss(was: .fullTunnel, switching: false))
    }

    @Test func aQueuedLinkRestartIsDecidedByTheModeWhenItRuns() {
        #expect(ModeTransitions.restart(modeWhenRun: .off) == nil, "an Off that ran first stays off")
        #expect(ModeTransitions.restart(modeWhenRun: .direct) == ModeTransitions.Restart(announceRemoved: nil))
        #expect(ModeTransitions.restart(modeWhenRun: .fullTunnel) == ModeTransitions.Restart(announceRemoved: .fullTunnel))
        #expect(ModeTransitions.restart(modeWhenRun: .systemProxy)?.announceRemoved == .systemProxy, "the mode switched on ahead of it is the one reported")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
