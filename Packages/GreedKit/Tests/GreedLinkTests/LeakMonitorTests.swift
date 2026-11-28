import Foundation
import GreedProtocol
import Testing

@testable import GreedLink

private let MiB: UInt64 = 1 << 20

extension LinkTests {
    @Suite struct LeakMonitorTests {
        // MARK: Counter arithmetic

        @Test func bytesOnAnInterfaceGreedDoesNotUseAreAllBypass() {
            var t = BypassTracker(window: 600)
            t.record(now: 0, counters: ["en5": 100 * MiB], watched: ["en5"], ownPayloadTotal: 0, ownInterface: nil)
            #expect(t.bypassedBytes(now: 0) == 0, "the first sample only sets the baseline")
            t.record(now: 5, counters: ["en5": 103 * MiB], watched: ["en5"], ownPayloadTotal: 0, ownInterface: nil)
            #expect(t.bypassedBytes(now: 5) == 3 * MiB)
            t.record(now: 10, counters: ["en5": 104 * MiB], watched: ["en5"], ownPayloadTotal: 0, ownInterface: nil)
            #expect(t.bypassedBytes(now: 10) == 4 * MiB)
        }

        @Test func greedsOwnBytesOnTheLinkInterfaceAreSubtractedWithHeaderOverhead() {
            var t = BypassTracker(window: 600, wireOverhead: 1.25, noiseBytes: 0)
            t.record(now: 0, counters: ["en5": 0], watched: ["en5"], ownPayloadTotal: 0, ownInterface: "en5")
            // 8 MiB on the wire; Greed relayed 4 MiB of payload = 5 MiB on the wire at 1.25; 3 MiB is unexplained.
            t.record(now: 5, counters: ["en5": 8 * MiB], watched: ["en5"], ownPayloadTotal: 4 * MiB, ownInterface: "en5")
            #expect(t.bypassedBytes(now: 5) == 3 * MiB)
        }

        @Test func greedsOwnTrafficAloneIsNeverABypassAndNeverGoesNegative() {
            var t = BypassTracker(window: 600, wireOverhead: 1.15, noiseBytes: 0)
            t.record(now: 0, counters: ["en5": 0], watched: ["en5"], ownPayloadTotal: 0, ownInterface: "en5")
            // The wire carried less than the overhead estimate (compression, a tail of acks not yet counted).
            t.record(now: 5, counters: ["en5": 9 * MiB], watched: ["en5"], ownPayloadTotal: 10 * MiB, ownInterface: "en5")
            #expect(t.bypassedBytes(now: 5) == 0)
        }

        @Test func idleChatterBelowTheNoiseFloorIsIgnored() {
            var t = BypassTracker(window: 600, wireOverhead: 1.15, noiseBytes: 8 * 1024)
            t.record(now: 0, counters: ["en5": 0], watched: ["en5"], ownPayloadTotal: 0, ownInterface: nil)
            for i in 1...50 { t.record(now: Double(i * 5), counters: ["en5": UInt64(i) * 4096], watched: ["en5"], ownPayloadTotal: 0, ownInterface: nil) }
            #expect(t.bypassedBytes(now: 250) == 0)
        }

        @Test func theWindowSlides() {
            var t = BypassTracker(window: 600, wireOverhead: 1.15, noiseBytes: 0)
            t.record(now: 0, counters: ["en5": 0], watched: ["en5"], ownPayloadTotal: 0, ownInterface: nil)
            t.record(now: 100, counters: ["en5": 5 * MiB], watched: ["en5"], ownPayloadTotal: 0, ownInterface: nil)
            t.record(now: 400, counters: ["en5": 7 * MiB], watched: ["en5"], ownPayloadTotal: 0, ownInterface: nil)
            #expect(t.bypassedBytes(now: 400) == 7 * MiB)
            #expect(t.bypassedBytes(now: 701) == 2 * MiB, "the first 5 MiB sample is older than 10 minutes")
            #expect(t.bypassedBytes(now: 1100) == 0)
        }

        @Test func aCounterThatGoesBackwardsMeansTheInterfaceWasRecreatedAndCountsNothing() {
            var t = BypassTracker(window: 600, noiseBytes: 0)
            t.record(now: 0, counters: ["en5": 50 * MiB], watched: ["en5"], ownPayloadTotal: 0, ownInterface: nil)
            t.record(now: 5, counters: ["en5": 1 * MiB], watched: ["en5"], ownPayloadTotal: 0, ownInterface: nil)
            #expect(t.bypassedBytes(now: 5) == 0)
            t.record(now: 10, counters: ["en5": 3 * MiB], watched: ["en5"], ownPayloadTotal: 0, ownInterface: nil)
            #expect(t.bypassedBytes(now: 10) == 2 * MiB, "counting resumes from the new baseline")
        }

        @Test func onlyWatchedInterfacesCountAndSeveralAreSummed() {
            var t = BypassTracker(window: 600, noiseBytes: 0)
            let before = ["en0": 0 * MiB, "en5": 0, "en6": 0]
            let after = ["en0": 900 * MiB, "en5": 2 * MiB, "en6": 3 * MiB]
            t.record(now: 0, counters: before, watched: ["en5", "en6"], ownPayloadTotal: 0, ownInterface: nil)
            t.record(now: 5, counters: after, watched: ["en5", "en6"], ownPayloadTotal: 0, ownInterface: nil)
            #expect(t.bypassedBytes(now: 5) == 5 * MiB, "en0 is not hotspot-facing")
        }

        @Test func aWatchedInterfaceThatAppearsLaterStartsFromItsFirstReading() {
            var t = BypassTracker(window: 600, noiseBytes: 0)
            t.record(now: 0, counters: ["en0": 1], watched: ["en5"], ownPayloadTotal: 0, ownInterface: nil)
            t.record(now: 5, counters: ["en0": 2, "en5": 40 * MiB], watched: ["en5"], ownPayloadTotal: 0, ownInterface: nil)
            #expect(t.bypassedBytes(now: 5) == 0, "no baseline yet for en5, so the 40 MiB it already had is not a bypass")
            t.record(now: 10, counters: ["en5": 41 * MiB], watched: ["en5"], ownPayloadTotal: 0, ownInterface: nil)
            #expect(t.bypassedBytes(now: 10) == MiB)
        }

        @Test func realCountersCanBeRead() {
            let counters = SystemInterfaceCounters().counters()
            #expect(counters["lo0"] != nil, "lo0 always exists; got \(counters.keys.sorted())")
        }

        // MARK: Which interface faces the hotspot

        @Test func theHotspotInterfaceIsWhereTheRouterIsTheAddressThePhoneListsForItself() {
            let routers = [
                LinkCandidate(host: "192.168.1.1", interface: "en0", origin: .defaultRouter),
                LinkCandidate(host: "172.20.10.1", interface: "en5", origin: .defaultRouter),
                LinkCandidate(host: "fe80::1", interface: "en5", origin: .defaultRouter),
            ]
            let phone = [
                PhoneAddress(interface: "bridge100", family: "ipv4", address: "172.20.10.1"),
                PhoneAddress(interface: "en0", family: "ipv6", address: "fe80::77%en0"),
            ]
            #expect(LeakWatch.hotspotInterfaces(routers: routers, phoneAddresses: phone) == ["en5"])
            #expect(LeakWatch.hotspotInterfaces(routers: routers, phoneAddresses: []).isEmpty)
        }

        @Test func theBypassCheckStillSeesTheAddressesOnThePhonesJoinedWifi() {
            // The dial candidates leave en0 addresses out; the bypass check must not.
            let routers = [LinkCandidate(host: "192.168.1.1", interface: "en0", origin: .defaultRouter)]
            let phone = [PhoneAddress(interface: "en0", family: "ipv4", address: "192.168.1.1")]
            #expect(LeakWatch.hotspotInterfaces(routers: routers, phoneAddresses: phone) == ["en0"])
        }

        // MARK: Warnings

        private func status(hotspot: Bool, lan: LanAccess = .off) -> StatusResponse {
            var s = StatusResponse.example
            s.hotspotActive = hotspot
            s.lanAccess = lan
            return s
        }

        @Test func hotspotActiveWarnsAndExplainsInstantHotspot() {
            let w = LinkWarnings.compute(phone: status(hotspot: true), link: .usb, lanEnabled: false, bypassedBytes: 0, bypassWindowMinutes: 10)
            #expect(w.map(\.kind) == [.hotspotActive])
            #expect(w[0].message.contains("Instant Hotspot"))
        }

        @Test func overLanTheHotspotWarningSaysThisMacIsOnIt() {
            let w = LinkWarnings.compute(phone: status(hotspot: true), link: .lan, lanEnabled: true, bypassedBytes: 0, bypassWindowMinutes: 10)
            #expect(w.first?.message.contains("reaches the phone over it") == true)
        }

        @Test func bypassWarnsOnlyFromOneMiBAndReportsMegabytes() {
            #expect(LinkWarnings.compute(phone: nil, link: .usb, lanEnabled: false, bypassedBytes: MiB - 1, bypassWindowMinutes: 10).isEmpty)
            let w = LinkWarnings.compute(phone: nil, link: .usb, lanEnabled: false, bypassedBytes: 12 * MiB + MiB / 2, bypassWindowMinutes: 10)
            #expect(w.map(\.kind) == [.hotspotBypass])
            #expect(w[0].message == "12.5 MB bypassed Greed in the last 10 min on the interface facing the phone's hotspot.")
        }

        @Test func lanNotArmedOnlyWhenTheMacWantsLanAndTheUsbPhoneRefusesIt() {
            #expect(LinkWarnings.compute(phone: status(hotspot: false, lan: .off), link: .usb, lanEnabled: true, bypassedBytes: 0, bypassWindowMinutes: 10).map(\.kind) == [.lanNotArmed])
            #expect(LinkWarnings.compute(phone: status(hotspot: false, lan: .off), link: .usb, lanEnabled: true, bypassedBytes: 0, bypassWindowMinutes: 10).map(\.message) == ["Hotspot access is off on the iPhone."])
            #expect(LinkWarnings.compute(phone: status(hotspot: false, lan: .on), link: .usb, lanEnabled: true, bypassedBytes: 0, bypassWindowMinutes: 10).isEmpty)
            #expect(LinkWarnings.compute(phone: status(hotspot: false, lan: .off), link: .usb, lanEnabled: false, bypassedBytes: 0, bypassWindowMinutes: 10).isEmpty)
        }
    }
}

extension StatusResponse {
    /// A decoded status from the real router, so the test does not hand-build 20 fields.
    static var example: StatusResponse {
        let json = """
        {"apiVersion":1,"appVersion":"t","gitSHA":"t","instanceID":"i","isSimulator":true,"uptimeSeconds":1,"appState":"active",
        "listener":{"state":"ready","bindStrategy":"loopbackOnly","restarts":0,"port":1},"sessions":{"active":0,"total":0,"refused":0},
        "bytesUp":0,"bytesDown":0,"keepalive":{"foregroundHold":{"enabled":false,"phase":"off","interruptions":0},
        "silentAudio":{"enabled":false,"phase":"off","interruptions":0},"location":{"enabled":false,"phase":"off","interruptions":0}},
        "suspensionCount":0,"egressPolicy":"systemDefault","cellular":{"status":"unknown","supportsIPv4":false,"supportsIPv6":false},
        "hotspotActive":false,"labMode":false,"lanAccess":"off","bundleID":"b","signingExpiry":null,"backgroundModes":[]}
        """
        return try! GreedJSON.decode(StatusResponse.self, from: Array(json.utf8))
    }
}
