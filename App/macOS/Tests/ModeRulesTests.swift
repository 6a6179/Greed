import Foundation
import GreedHelperProtocol
import GreedLink
import Testing

@Suite struct ModeRulesTests {
    static func context(
        helper: HelperSetup = .installed(version: HelperProtocolInfo.version), compatible: Bool = true, bundle: Bool = true,
        mac: MacFacts = MacFacts(hasPrimaryService: true, conflicts: [], staleProxies: []), phone: PhoneReadiness = .serving
    ) -> ModeContext {
        ModeContext(helper: helper, helperCompatible: compatible, bundleHasHelperFiles: bundle, mac: mac, phone: phone)
    }

    @Test func offAndDirectAreAlwaysAvailable() {
        let worst = Self.context(helper: .notInstalled, mac: MacFacts(hasPrimaryService: false, conflicts: [], staleProxies: []), phone: .notServing(headline: "x", fix: nil))
        #expect(ModeRules.availability(of: .off, worst) == .available)
        #expect(ModeRules.availability(of: .direct, worst) == .available)
    }

    @Test func privilegedModesNeedTheHelper() {
        for mode in [Mode.systemProxy, .fullTunnel] {
            let missing = ModeRules.availability(of: mode, Self.context(helper: .notInstalled))
            #expect(missing.action == .installHelper)
            #expect(missing.reason?.contains("not installed") == true)

            let old = ModeRules.availability(of: mode, Self.context(helper: .outdated(version: "0.9.0")))
            #expect(old.action == .updateHelper)
            #expect(old.reason?.contains("0.9.0") == true)

            let orphan = ModeRules.availability(of: mode, Self.context(helper: .orphaned("missing the helper binary")))
            #expect(orphan.action == .repairHelper)

            let skew = ModeRules.availability(of: mode, Self.context(compatible: false))
            #expect(skew.action == .updateHelper)
        }
    }

    @Test func noInstallOfferWhenTheBundleHasNoHelperFiles() {
        let result = ModeRules.availability(of: .systemProxy, Self.context(helper: .notInstalled, bundle: false))
        #expect(result.action == nil)
        #expect(result.reason != nil)
    }

    @Test func systemProxyNeedsAPrimaryServiceAndOffersTunnelWithoutSwitching() {
        let none = MacFacts(hasPrimaryService: false, conflicts: [], staleProxies: [])
        let result = ModeRules.availability(of: .systemProxy, Self.context(mac: none))
        #expect(result.reason == "System proxy needs a Mac network. Switch to Full tunnel?")
        #expect(result.action == .switchTo(.fullTunnel))
        // The tunnel does not need a primary service.
        #expect(ModeRules.availability(of: .fullTunnel, Self.context(mac: none)) == .available)
    }

    @Test func tunnelNamesTheCulpritOfAConflict() {
        let conflict = ConflictReport(kind: .foreignDefaultRoute, interface: "utun4", culprit: "Tailscale", detail: "Tailscale owns the default route on utun4.")
        let mac = MacFacts(hasPrimaryService: true, conflicts: [conflict], staleProxies: [])
        let result = ModeRules.availability(of: .fullTunnel, Self.context(mac: mac))
        #expect(result.reason?.contains("Tailscale") == true)
        #expect(result.action == .switchTo(.systemProxy))
        #expect(ModeRules.availability(of: .systemProxy, Self.context(mac: mac)) == .available)
    }

    @Test func aDevelopmentHelperIgnoresTheRealMacFacts() {
        let conflict = ConflictReport(kind: .foreignDefaultRoute, interface: "utun4", culprit: "Tailscale", detail: "x")
        let mac = MacFacts(hasPrimaryService: false, conflicts: [conflict], staleProxies: [])
        let dev = Self.context(helper: .devOverride(path: "/tmp/x.sock"), mac: mac)
        #expect(ModeRules.availability(of: .fullTunnel, dev) == .available)
        #expect(ModeRules.availability(of: .systemProxy, dev) == .available)
    }

    @Test func aPhoneThatCannotCarryTrafficBlocksSystemWideModes() {
        let phone = PhoneReadiness.notServing(headline: "No iPhone found", fix: "Plug the iPhone in.")
        for mode in [Mode.systemProxy, .fullTunnel] {
            let result = ModeRules.availability(of: mode, Self.context(phone: phone))
            #expect(result.reason?.contains("No iPhone found") == true)
            #expect(result.reason?.contains("cut the Mac off") == true)
        }
        #expect(ModeRules.availability(of: .systemProxy, Self.context(phone: .unknown)) == .available)
    }

    @Test func readinessFollowsTheHealthMapping() throws {
        #expect(ModeRules.readiness(of: nil) == .unknown)
        #expect(ModeRules.readiness(of: try TestSnapshot.make(state: .ready)) == .serving)
        #expect(ModeRules.readiness(of: try TestSnapshot.make(state: .hotspotActive)) == .serving)
        #expect(ModeRules.readiness(of: try TestSnapshot.make(state: .checking, usbmuxReachable: false)) == .unknown)
        for state in [PhoneState.noDevice, .lockedOrUntrusted, .appNotListening, .phoneSuspended, .noCellular, .apiMismatch] {
            guard case .notServing = ModeRules.readiness(of: try TestSnapshot.make(state: state)) else {
                Issue.record("\(state) should not count as serving")
                continue
            }
        }
    }

    @Test func killSwitchWaitsOutTheGraceOnlyWhenOff() {
        let now = Date()
        let since = now.addingTimeInterval(-KillSwitchPolicy.graceSeconds - 1)
        #expect(!KillSwitchPolicy.shouldDisconnect(killSwitchOn: true, phoneUnavailableSince: since, now: now))
        #expect(KillSwitchPolicy.shouldDisconnect(killSwitchOn: false, phoneUnavailableSince: since, now: now))
        #expect(!KillSwitchPolicy.shouldDisconnect(killSwitchOn: false, phoneUnavailableSince: now.addingTimeInterval(-5), now: now))
        #expect(!KillSwitchPolicy.shouldDisconnect(killSwitchOn: false, phoneUnavailableSince: nil, now: now))
    }

    @Test func modeArguments() {
        #expect(Mode(argument: "proxy") == .systemProxy)
        #expect(Mode(argument: "TUNNEL") == .fullTunnel)
        #expect(Mode(argument: "direct") == .direct)
        #expect(Mode(argument: "bogus") == nil)
    }
}
