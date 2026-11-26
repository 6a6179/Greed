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
    }

    @Test func theLogLineCarriesTheReasonOnOneLine() {
        let notice = Notice(id: "mode-failed", severity: .error, title: "Full tunnel did not start", body: "DNS readiness: no answer\nsecond line", actions: [])
        let line = NoticeFactory.logLine(for: notice)
        #expect(line == "notice mode-failed: Full tunnel did not start: DNS readiness: no answer second line")
    }

    @Test func automaticRestoresAreWarnings() {
        let auto = NoticeFactory.restoredByHelper(Self.record(.pingTimeout), mode: .systemProxy)
        #expect(auto.severity == .warning)
        #expect(auto.title == "System proxy was switched off")
        let asked = NoticeFactory.restoredByHelper(Self.record(.requested), mode: .fullTunnel)
        #expect(asked.severity == .info)
        let none = NoticeFactory.restoredByHelper(nil, mode: .fullTunnel)
        #expect(none.body.contains("no record"))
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
        #expect(text.contains("Wi-Fi"))
        #expect(text.contains("You changed the proxy settings of USB LAN"))
        #expect(text.contains("Old Ethernet no longer exists"))
        #expect(text.contains("tunnel was taken down"))
        #expect(text.contains("1 leftover"))
        #expect(text.contains("boom"))
    }

    @Test func conflictNamesTheCulpritAndChangedNothing() {
        let body = HelperErrorBody(
            code: .conflict, message: "conflict",
            conflicts: [ConflictReport(kind: .foreignDefaultRoute, interface: "utun4", culprit: "Tailscale", detail: "Tailscale owns the default route on utun4.")]
        )
        let notice = NoticeFactory.failed(body, mode: .fullTunnel)
        #expect(notice.body.contains("Tailscale"))
        #expect(notice.body.contains("has not changed anything"))
        #expect(notice.actions.contains(.switchTo(.systemProxy)))
    }

    @Test func verifyFailureSaysWhichCheck() {
        let v = TunnelVerification(primaryServiceIsGreed: true, firstResolverIsGreed: false, publicRouteUsesTunnel: true)
        let text = NoticeFactory.verificationText(v)
        #expect(text.contains("DNS"))
        #expect(!text.contains("primary"))
        let notice = NoticeFactory.failed(HelperErrorBody(code: .verifyFailed, message: "m", verification: v), mode: .fullTunnel)
        #expect(notice.body.contains("took it down again"))
    }

    @Test func noPrimaryServiceOffersTunnelButDoesNotSwitch() {
        let notice = NoticeFactory.failed(HelperErrorBody(code: .noPrimaryService, message: "m"), mode: .systemProxy)
        #expect(notice.body.contains("Switch to Full tunnel?"))
        #expect(notice.actions.contains(.switchTo(.fullTunnel)))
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
        #expect(notice.title == "Cannot reach the helper")
        #expect(notice.actions.contains(.openHelperWindow))
    }

    @Test func staleProxyBanner() {
        let stale = [StaleProxy(serviceID: "A", serviceName: "Wi-Fi", protocols: ["HTTP", "SOCKS"], port: 47080)]
        let withHelper = NoticeFactory.staleProxy(stale, helperUsable: true, command: "sudo x 47080")
        #expect(withHelper?.actions.first == .restoreStaleProxy)
        #expect(withHelper?.body.contains("127.0.0.1:47080") == true)
        let without = NoticeFactory.staleProxy(stale, helperUsable: false, command: "sudo x 47080")
        #expect(!(without?.actions.contains(.restoreStaleProxy) ?? true))
        #expect(without?.actions.contains(.copy(label: "Copy restore command", text: "sudo x 47080")) == true)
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
        #expect(busy?.body.contains("using the helper") == true)
        #expect(busy?.actions.contains(.copy(label: "Copy restore command", text: "sudo x 47081")) == true)
    }

    @Test func helperProblemsOnlyForBrokenInstalls() {
        #expect(NoticeFactory.helperProblem(.outdated(version: "0.1.0"))?.actions.contains(.updateHelper) == true)
        #expect(NoticeFactory.helperProblem(.orphaned("missing helper.plist"))?.title.contains("left on this Mac") == true)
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

    @Test func failPolicyTextComesFromTheHelperTable() {
        #expect(FailPolicyText.lines(for: .direct).isEmpty)
        let tunnel = FailPolicyText.lines(for: .fullTunnel)
        #expect(tunnel.count == FailPolicy.Event.allCases.count)
        #expect(tunnel.first?.contains("kill switch") == true)
        #expect(FailPolicyText.lines(for: .systemProxy).count == FailPolicy.Event.allCases.count)
    }
}
