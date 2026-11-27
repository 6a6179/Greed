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
            #expect(missing.reason == "Needs helper")

            let old = ModeRules.availability(of: mode, Self.context(helper: .outdated(version: "0.9.0")))
            #expect(old.action == .updateHelper)
            #expect(old.reason == "Helper out of date")

            let orphan = ModeRules.availability(of: mode, Self.context(helper: .orphaned("missing the helper binary")))
            #expect(orphan.action == .repairHelper)
            #expect(orphan.reason == "Helper half-installed")

            let skew = ModeRules.availability(of: mode, Self.context(compatible: false))
            #expect(skew.action == .updateHelper)
            #expect(skew.reason == "Helper out of date")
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
        #expect(result.reason == "No Mac network")
        #expect(result.action == .switchTo(.fullTunnel))
        // The tunnel does not need a primary service.
        #expect(ModeRules.availability(of: .fullTunnel, Self.context(mac: none)) == .available)
    }

    @Test func tunnelNamesTheCulpritOfAConflict() {
        let conflict = ConflictReport(kind: .foreignDefaultRoute, interface: "utun4", culprit: "Tailscale", detail: "Tailscale owns the default route on utun4.")
        let mac = MacFacts(hasPrimaryService: true, conflicts: [conflict], staleProxies: [])
        let result = ModeRules.availability(of: .fullTunnel, Self.context(mac: mac))
        #expect(result.reason == "Tunnel blocked: Tailscale owns the default route on utun4.")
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
        let phone = PhoneReadiness.notServing(headline: "No iPhone", fix: "Plug in and unlock.")
        for mode in [Mode.systemProxy, .fullTunnel] {
            let result = ModeRules.availability(of: mode, Self.context(phone: phone))
            #expect(result.reason == "No iPhone. Plug in and unlock.")
        }
        #expect(ModeRules.availability(of: .systemProxy, Self.context(phone: .unknown)) == .available)
    }

    @Test func readinessFollowsTheHealthMapping() throws {
        #expect(ModeRules.readiness(of: nil) == .unknown)
        #expect(ModeRules.readiness(of: try TestSnapshot.make(state: .ready)) == .serving)
        #expect(ModeRules.readiness(of: try TestSnapshot.make(state: .hotspotActive)) == .serving)
        #expect(ModeRules.readiness(of: try TestSnapshot.make(state: .checking, usbmuxReachable: false)) == .unknown)
        for state in [PhoneState.noDevice, .lockedOrUntrusted, .appNotListening, .phoneSuspended, .offNetwork, .noCellular, .apiMismatch] {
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

    // MARK: Names and advice

    @Test func modesHaveShortNamesAndKeepTheirFullTitles() {
        #expect(Mode.allCases.map(\.shortTitle) == ["Off", "Direct", "System", "Tunnel"])
        #expect(Mode.allCases.map(\.title) == ["Off", "Direct (SOCKS proxy)", "System proxy", "Full tunnel"])
    }

    @Test func theHelperStatusIsOneShortPhrase() {
        #expect(HelperSetup.notInstalled.status == "Not installed")
        #expect(HelperSetup.installed(version: "1.0.0").status == "Installed")
        #expect(HelperSetup.outdated(version: "0.9.0").status == "Update needed")
        #expect(HelperSetup.orphaned("x").status == "Half-installed")
        #expect(HelperSetup.devOverride(path: "/tmp/x").status == "Dev helper (dry run)")
        #expect(HelperSetup.installed(version: "1.0.0").summary.contains("1.0.0"))
    }

    @Test func adviceIsTheFirstUnavailableModesReasonAndFix() {
        let system = Availability.unavailable(reason: "Needs helper", action: .installHelper)
        let tunnel = Availability.unavailable(reason: "Tunnel blocked: x", action: .switchTo(.systemProxy))
        #expect(ModeAdvice.make(system: system, tunnel: tunnel, glyph: .ready) == ModeAdvice(text: "Needs helper", action: .installHelper))
        #expect(ModeAdvice.make(system: .available, tunnel: tunnel, glyph: .off) == ModeAdvice(text: "Tunnel blocked: x", action: .switchTo(.systemProxy)))
        #expect(ModeAdvice.make(system: .unavailable(reason: "Needs helper", action: nil), tunnel: .available, glyph: .connecting)?.action == nil)
    }

    @Test func noAdviceWhenTheHeaderAlreadySaysWhyOrNothingIsWrong() {
        let system = Availability.unavailable(reason: "Needs helper", action: .installHelper)
        #expect(ModeAdvice.make(system: system, tunnel: system, glyph: .problem) == nil)
        #expect(ModeAdvice.make(system: .available, tunnel: .available, glyph: .ready) == nil)
    }

    @Test func modeArguments() {
        #expect(Mode(argument: "proxy") == .systemProxy)
        #expect(Mode(argument: "TUNNEL") == .fullTunnel)
        #expect(Mode(argument: "direct") == .direct)
        #expect(Mode(argument: "bogus") == nil)
    }
}
