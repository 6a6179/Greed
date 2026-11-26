import Foundation
import GreedHelperProtocol
import Testing

@Suite struct NoticeTests {
    static func record(_ reason: RestoreReason, _ report: RestoreReport = RestoreReport()) -> RestoreRecord {
        RestoreRecord(reason: reason, at: "2026-11-26T00:00:00Z", report: report)
    }

    @Test func everyRestoreReasonHasText() {
        for reason in RestoreReason.allCases {
            #expect(!NoticeFactory.reasonText(reason).isEmpty)
        }
        #expect(NoticeFactory.reasonText(.pingTimeout).contains("60"))
        #expect(NoticeFactory.reasonText(.clientDisconnected) == "Greed disconnected.")
    }

    @Test func theLogLineCarriesTheReasonOnOneLine() {
        let notice = Notice(id: "mode-failed", severity: .error, title: "Full tunnel did not start", body: "DNS readiness: no answer\nsecond line", actions: [])
        let line = NoticeFactory.logLine(for: notice)
        #expect(line == "notice mode-failed: Full tunnel did not start: DNS readiness: no answer second line")
    }

    @Test func automaticRestoresAreWarnings() {
        let auto = NoticeFactory.restoredByHelper(Self.record(.pingTimeout), mode: .systemProxy)
        #expect(auto.severity == .warning)
        #expect(auto.title == "System stopped")
        let asked = NoticeFactory.restoredByHelper(Self.record(.requested), mode: .fullTunnel)
        #expect(asked.severity == .info)
        let none = NoticeFactory.restoredByHelper(nil, mode: .fullTunnel)
        #expect(none.title == "Tunnel stopped")
        #expect(none.body == "Network restored. Reason unknown.")
        #expect(NoticeFactory.restoredByHelper(nil, mode: nil).title == "Greed switched off")
        #expect(NoticeFactory.restoredByHelper(Self.record(.requested), mode: nil).title == "Network restored")
    }

    @Test func leftAloneServicesAreNamed() {
        var report = RestoreReport()
        report.proxyRestored = [ServiceRef(id: "1", name: "Wi-Fi")]
        report.proxyLeftAlone = [ServiceRef(id: "2", name: "USB LAN")]
        report.proxyMissing = [ServiceRef(id: "3", name: "Old Ethernet")]
        report.tunnelTornDown = true
        report.staleStateRemoved = ["State:/Network/Service/x/DNS"]
        report.errors = ["boom"]
        let text = NoticeFactory.restoreSummary(Self.record(.clientDisconnected, report))
        #expect(text == "Greed disconnected. Restore incomplete. Proxy restored: Wi-Fi. Left alone (you changed it): USB LAN. Gone: Old Ethernet. Tunnel down. Cleared 1 entry. Problems: boom.")
    }

    @Test func conflictNamesTheCulpritAndChangedNothing() {
        let body = HelperErrorBody(
            code: .conflict, message: "conflict",
            conflicts: [ConflictReport(kind: .foreignDefaultRoute, interface: "utun4", culprit: "Tailscale", detail: "Tailscale owns the default route on utun4.")]
        )
        let notice = NoticeFactory.failed(body, mode: .fullTunnel)
        #expect(notice.body.contains("Tailscale"))
        #expect(notice.title == "Tunnel blocked")
        #expect(notice.body.contains("Nothing changed"))
        #expect(notice.actions.contains(.switchTo(.systemProxy)))
    }

    @Test func verifyFailureSaysWhichCheck() {
        let v = TunnelVerification(primaryServiceIsGreed: true, firstResolverIsGreed: false, publicRouteUsesTunnel: true)
        let text = NoticeFactory.verificationText(v)
        #expect(text.contains("DNS"))
        #expect(!text.contains("primary"))
        let notice = NoticeFactory.failed(HelperErrorBody(code: .verifyFailed, message: "m", verification: v), mode: .fullTunnel)
        #expect(notice.title == "Tunnel failed its check")
        #expect(notice.body == "Taken down. Failed: DNS.")
        #expect(NoticeFactory.verificationText(nil) == "Checks failed.")
    }

    @Test func noPrimaryServiceOffersTunnelButDoesNotSwitch() {
        let notice = NoticeFactory.failed(HelperErrorBody(code: .noPrimaryService, message: "m"), mode: .systemProxy)
        #expect(notice.title == "No Mac network")
        #expect(notice.body == "Use Tunnel?")
        #expect(notice.actions.contains(.switchTo(.fullTunnel)))
        #expect(NoticeAction.switchTo(.fullTunnel).title == "Use Tunnel")
    }

    @Test func everyHelperErrorCodeMapsToANotice() {
        for code in HelperErrorCode.allCases {
            let notice = NoticeFactory.failed(HelperErrorBody(code: code, message: "m"), mode: .systemProxy)
            #expect(!notice.title.isEmpty)
            #expect(!notice.body.isEmpty)
            #expect(!notice.actions.isEmpty)
        }
    }

    @Test func unreachableHelperPointsAtInstall() {
        let notice = NoticeFactory.failed(.unreachable("no socket at /var/run/app.greed.helper.sock"), mode: .systemProxy)
        #expect(notice.title == "Helper unreachable")
        #expect(notice.actions.contains(.openHelperWindow))
    }

    @Test func staleProxyBanner() {
        let stale = [StaleProxy(serviceID: "A", serviceName: "Wi-Fi", protocols: ["HTTP", "SOCKS"], port: 47080)]
        let withHelper = NoticeFactory.staleProxy(stale, helperUsable: true, command: "sudo x 47080")
        #expect(withHelper?.actions.first == .restoreStaleProxy)
        #expect(withHelper?.title == "Stale proxy setting")
        #expect(withHelper?.body == "Wi-Fi (HTTP, SOCKS) points at port 47080. Apps using it fail.")
        let without = NoticeFactory.staleProxy(stale, helperUsable: false, command: "sudo x 47080")
        #expect(!(without?.actions.contains(.restoreStaleProxy) ?? true))
        #expect(without?.actions.contains(.copy(label: "Copy command", text: "sudo x 47080")) == true)
        #expect(without?.body.hasSuffix("Use the Terminal command.") == true)
        #expect(NoticeFactory.staleProxy([], helperUsable: true, command: nil) == nil)
    }

    @Test func aSettingThatPointsAtTheLiveForwarderIsNotStale() {
        let stale = [StaleProxy(serviceID: "A", serviceName: "Wi-Fi", protocols: ["SOCKS"], port: 47080)]
        #expect(NoticeFactory.staleProxy(stale, helperUsable: true, command: nil, liveForwarderPort: 47080) == nil)
        let other = NoticeFactory.staleProxy(stale, helperUsable: true, command: nil, liveForwarderPort: 47081)
        #expect(other?.actions.contains(.restoreStaleProxy) == true)
    }

    @Test func theRestoreButtonIsHiddenWhileTheAppHoldsTheHelper() {
        let stale = [StaleProxy(serviceID: "A", serviceName: "Wi-Fi", protocols: ["SOCKS"], port: 47081)]
        let busy = NoticeFactory.staleProxy(stale, helperUsable: true, command: "sudo x 47081", liveForwarderPort: 47080, helperBusy: true)
        #expect(busy?.actions.contains(.restoreStaleProxy) == false)
        #expect(busy?.body.hasSuffix("Turn Greed off first.") == true)
        #expect(busy?.actions.contains(.copy(label: "Copy command", text: "sudo x 47081")) == true)
    }

    @Test func helperProblemsOnlyForBrokenInstalls() {
        #expect(NoticeFactory.helperProblem(.outdated(version: "0.1.0"))?.actions.contains(.updateHelper) == true)
        #expect(NoticeFactory.helperProblem(.orphaned("missing helper.plist"))?.title == "Helper half-installed")
        #expect(NoticeFactory.helperProblem(.outdated(version: "0.1.0"))?.title == "Helper out of date")
        #expect(NoticeFactory.helperProblem(.notInstalled) == nil)
        #expect(NoticeFactory.helperProblem(.installed(version: "1.0.0")) == nil)
    }

    @Test func liveStateNotices() {
        #expect(NoticeFactory.liveConflict([]) == nil)
        let c = ConflictReport(kind: .foreignResolver, interface: nil, culprit: nil, detail: "DNS overridden.")
        #expect(NoticeFactory.liveConflict([c])?.body.contains("DNS overridden.") == true)
        let ok = TunnelVerification(primaryServiceIsGreed: true, firstResolverIsGreed: true, publicRouteUsesTunnel: true)
        #expect(NoticeFactory.liveVerification(ok) == nil)
        #expect(NoticeFactory.liveVerification(TunnelVerification(primaryServiceIsGreed: false, firstResolverIsGreed: true, publicRouteUsesTunnel: true)) != nil)
    }

    @Test func theDevHelperNoticeSaysItChangesNothing() {
        let n = NoticeFactory.devHelper(path: "/tmp/x.sock")
        #expect(n.severity == .info)
        #expect(n.title == "Dev helper (dry run)")
        #expect(n.body == "Changes nothing on this Mac. Socket: /tmp/x.sock.")
    }

    @Test func actionTitlesAreShort() {
        #expect(NoticeAction.installHelper.title == "Install…")
        #expect(NoticeAction.updateHelper.title == "Update…")
        #expect(NoticeAction.restoreStaleProxy.title == "Restore")
        #expect(NoticeAction.retry(.fullTunnel).title == "Retry")
        #expect(NoticeAction.switchTo(.systemProxy).title == "Use System")
        #expect(NoticeAction.openHelperWindow.title == "Helper…")
        #expect(NoticeAction.dismiss.title == "Dismiss")
    }

    @Test func failPolicyTextHasAShortLineForEveryRowOfTheHelperTable() {
        #expect(FailPolicyText.lines(for: .direct).isEmpty)
        for entry in FailPolicy.table {
            let line = FailPolicyText.line(entry.mode, entry.event)
            #expect(!line.isEmpty && line.count < 50, "\(entry.mode) \(entry.event)")
            #expect(line != entry.text)
        }
        for mode in [Mode.systemProxy, .fullTunnel] {
            let lines = FailPolicyText.lines(for: mode)
            // One line per event, then the kill-switch-off line.
            #expect(lines.count == FailPolicy.Event.allCases.count + 1)
            #expect(lines.last == "Kill switch off: normal network after 20 s.")
        }
        #expect(FailPolicyText.lines(for: .fullTunnel).first == "iPhone gone: traffic stops.")
        #expect(FailPolicyText.lines(for: .systemProxy).first == "iPhone gone: apps fail until it returns.")
        #expect(FailPolicyText.killSwitchNote == "Kill switch holds only while Greed runs. If it dies, normal network returns.")
    }
}

@Suite struct RestoreClaimTests {
    @Test func connectionLostWithoutRecordDoesNotClaimRestore() {
        let n = NoticeFactory.connectionLost("timeout", record: nil, mode: .systemProxy)
        #expect(n.body == "Helper connection lost (timeout). Restore unconfirmed.")
    }
}
