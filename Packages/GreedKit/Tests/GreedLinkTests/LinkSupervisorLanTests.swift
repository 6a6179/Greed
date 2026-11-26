import Foundation
import GreedProtocol
import GreedProxy
import GreedTestSupport
import Testing

@testable import GreedLink

private func reaches(_ supervisor: LinkSupervisor, timeout: Double = 10, _ predicate: @Sendable @escaping (LinkSnapshot) -> Bool) async -> Bool {
    await waitUntil(timeout: timeout) { predicate(await supervisor.current()) }
}

private func lanOptions(
    store: PairingStore, candidates: [LinkCandidate] = [], routers: [LinkCandidate] = [], counters: any InterfaceCounterSource = FakeCounters(),
    enabled: Bool = true, monitorBypass: Bool = false
) -> LanOptions {
    var o = LanOptions()
    o.enabled = enabled
    o.monitorBypass = monitorBypass
    o.store = store
    o.routers = StaticSource(list: routers)
    o.resolver = NoInterfaces()
    o.counters = counters
    o.addressRefreshInterval = 3600
    o.discovery = { _, _ in LanDiscovery(sources: [StaticSource(list: candidates)], table: StaticTable(list: []), allowLoopback: true) }
    return o
}

private func configuration(_ mux: FakeUsbmuxd, lan: LanOptions, usbRecheckInterval: Double = 15) -> LinkConfiguration {
    LinkConfiguration(
        usbmux: UsbmuxClient(socketPath: mux.socketPath), forwarderPort: 0, healthyInterval: 0.2, unhealthyBackoff: [0.05, 0.1], idleInterval: 0.3,
        silenceDeadline: 0.6, probeDeadline: 3, lan: lan, usbRecheckInterval: usbRecheckInterval
    )
}

extension LinkTests {
    @Suite struct LinkSupervisorLanTests {
        @Test func usbIsPreferredThePairingIsFetchedThenLanTakesOverWhenUsbGoesAndUsbReclaimsIt() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [.init(deviceID: 1, udid: fakeUDID)])
            defer { mux.stop() }
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)

            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: lanOptions(store: store, candidates: [phone.candidate()])))
            let forwarderPort = try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            // USB first, and the token arrives over it.
            #expect(await reaches(supervisor) { $0.state == .ready && $0.link == .usb })
            #expect(await waitUntil { (try? store.load())?.instanceID == phone.instanceID })
            #expect(await reaches(supervisor) { $0.lan.paired && $0.lan.pairedInstanceID == phone.instanceID })
            // With USB there, no LAN connection was ever made.
            #expect(await phone.engine.snapshot().sessions.refused == 0)

            // Unplug: the paired phone is found on the LAN.
            mux.detach(deviceID: 1)
            #expect(await reaches(supervisor) { $0.link == .lan && $0.state == .ready })
            let onLan = await supervisor.current()
            #expect(onLan.lan.activeCandidate?.contains("::1") == true)
            #expect(onLan.phone?.instanceID == phone.instanceID)
            #expect(!onLan.forwarder.fastReject)
            let viaLan = try await curlThroughSocks(proxyPort: forwarderPort, url: "http://127.0.0.1:\(origin.port)/hello")
            #expect(viaLan.exitCode == 0)

            // Plug in again: USB wins.
            mux.attach(.init(deviceID: 2, udid: fakeUDID))
            #expect(await reaches(supervisor) { $0.link == .usb && $0.state == .ready })
            let viaUsb = try await curlThroughSocks(proxyPort: forwarderPort, url: "http://127.0.0.1:\(origin.port)/hello")
            #expect(viaUsb.exitCode == 0)
        }

        // MARK: A USB cable that is attached but silent

        @Test func aSilentUsbCableWithAWorkingLanFallsBackToTheLanAndUsbTakesBackWhenItAnswers() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [.init(deviceID: 1, udid: fakeUDID)])
            defer { mux.stop() }
            mux.faults.acceptThenSilent = true
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: lanOptions(store: store, candidates: [phone.candidate()]), usbRecheckInterval: 0.3))
            let port = try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            #expect(await reaches(supervisor) { $0.state == .ready && $0.link == .lan && $0.usbSilent })
            let snap = await supervisor.current()
            #expect(!snap.forwarder.fastReject)
            #expect(snap.usbSilentDetail != nil)
            #expect(snap.phoneUDID == nil, "the status came over the LAN, not from the attached device")
            let viaLan = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello")
            #expect(viaLan.exitCode == 0)

            mux.faults.acceptThenSilent = false
            #expect(await reaches(supervisor) { $0.link == .usb && $0.state == .ready && !$0.usbSilent })
            let viaUsb = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello")
            #expect(viaUsb.exitCode == 0)
        }

        @Test func aClientHeldAtStartupGoesToTheLanNotTheSilentCable() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [.init(deviceID: 1, udid: fakeUDID)])
            defer { mux.stop() }
            mux.faults.acceptThenSilent = true
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: lanOptions(store: store, candidates: [phone.candidate()])))
            let port = try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            let early = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello", maxTime: 8)
            #expect(early.exitCode == 0, "a client that arrives before the first probe must not be dialled over the silent cable")
            #expect(await supervisor.current().link == .lan)
        }

        @Test func attachingASilentCableNeverTakesTheLinkAwayFromAWorkingLan() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            mux.faults.acceptThenSilent = true
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: lanOptions(store: store, candidates: [phone.candidate()])))
            let port = try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.link == .lan && $0.state == .ready })

            let seen = Locked<[LinkSnapshot]>([])
            let stream = await supervisor.snapshots()
            let collector = Task { for await snapshot in stream { seen.withLock { $0.append(snapshot) } } }
            defer { collector.cancel() }
            mux.attach(.init(deviceID: 1, udid: fakeUDID))
            #expect(await reaches(supervisor) { $0.usbSilent })
            let during = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello")
            #expect(during.exitCode == 0)

            let all = seen.withLock { $0 }
            #expect(all.contains { $0.devices.count == 1 })
            #expect(!all.contains { $0.link == .usb }, "no snapshot may show the silent cable as the link")
            #expect(!all.contains { $0.state != .ready }, "the phone was reachable the whole time")
            #expect(!all.contains { $0.forwarder.fastReject })
        }

        @Test func aSilentCableAndADeadLanIsStillANonAnsweringPhone() async throws {
            let phone = try await LanPhone.start()
            let mux = try phone.fakeMux(devices: [.init(deviceID: 1, udid: fakeUDID)])
            defer { mux.stop() }
            mux.faults.acceptThenSilent = true
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            await phone.stop()
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: lanOptions(store: store, candidates: [phone.candidate()])))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            #expect(await reaches(supervisor) { $0.state == .phoneSuspended })
            let snap = await supervisor.current()
            #expect(snap.forwarder.fastReject)
            #expect(!snap.usbSilent)
            #expect(snap.link == .usb)
        }

        @Test func aSilentCableWithTheLanOffOrUnpairedKeepsTheUsbOnlyBehaviour() async throws {
            for (enabled, pairs) in [(false, true), (true, false)] {
                let phone = try await LanPhone.start()
                let mux = try phone.fakeMux(devices: [.init(deviceID: 1, udid: fakeUDID)])
                mux.faults.acceptThenSilent = true
                let dir = try temporaryDirectory("sup")
                let store = PairingStore(directory: dir)
                if pairs { try store.save(phone.pairing) }
                let supervisor = LinkSupervisor(
                    configuration: configuration(mux, lan: lanOptions(store: store, candidates: [phone.candidate()], enabled: enabled))
                )
                try await supervisor.start()
                #expect(await reaches(supervisor) { $0.state == .phoneSuspended })
                let snap = await supervisor.current()
                #expect(snap.link == .usb && !snap.usbSilent && snap.forwarder.fastReject)
                #expect(await phone.engine.snapshot().sessions.total == 0, "the LAN is not tried without LAN access and a pairing")
                await supervisor.stop()
                mux.stop()
                await phone.stop()
                try? FileManager.default.removeItem(at: dir)
            }
        }

        @Test func anUnpairedMacDoesNotUseTheLanAndSaysWhy() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: lanOptions(store: PairingStore(directory: dir), candidates: [phone.candidate()])))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            #expect(await reaches(supervisor) { $0.state == .noDevice && $0.usbmuxReachable })
            try await Task.sleep(for: .milliseconds(800))
            let snap = await supervisor.current()
            #expect(snap.link == .none && !snap.lan.paired)
            #expect(snap.lan.lastError?.contains("not paired") == true)
            #expect(snap.forwarder.fastReject)
            #expect(await phone.engine.snapshot().sessions.total == 0, "no LAN connection may be tried without a pairing")
        }

        @Test func withLanOffTheLanIsNeverTouchedEvenWhenPaired() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: lanOptions(store: store, candidates: [phone.candidate()], enabled: false)))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            #expect(await reaches(supervisor) { $0.state == .noDevice })
            try await Task.sleep(for: .milliseconds(800))
            #expect(await supervisor.current().link == .none)
            #expect(await phone.engine.snapshot().sessions.total == 0)
        }

        @Test func aPairedPhoneWithNoUsbIsUsedOnTheLanAndASilentLanIsReportedAsLost() async throws {
            let phone = try await LanPhone.start()
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: lanOptions(store: store, candidates: [phone.candidate()])))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            #expect(await reaches(supervisor) { $0.link == .lan && $0.state == .ready })
            await phone.stop()
            // Two failed probes in a row leave the ready state; the link is gone, not "never there".
            #expect(await reaches(supervisor) { $0.link == .none && $0.state != .ready })
            let snap = await supervisor.current()
            #expect(snap.forwarder.fastReject)
            #expect(snap.lan.lastError != nil)
        }

        @Test func aRotatedTokenIsPickedUpOverUsbAndTheStaleOneNeverWorksOnTheLan() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            var stale = phone.pairing
            stale.token = AuthToken.generate().base64URL
            try store.save(stale)
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: lanOptions(store: store, candidates: [phone.candidate()])))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            try await Task.sleep(for: .milliseconds(800))
            #expect(await supervisor.current().link == .none, "a stale token gets no LAN link")
            mux.attach(.init(deviceID: 1, udid: fakeUDID))
            #expect(await reaches(supervisor) { $0.link == .usb && $0.state == .ready })
            #expect(await waitUntil { (try? store.load())?.token == phone.token.base64URL }, "the USB link re-reads the token")
        }

        // MARK: Hotspot warnings and the bypass counter through the supervisor

        @Test func hotspotActiveShowsUpAsAWarningInTheSnapshot() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            rig.phone.provider.setHotspotActive(true)
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.state == .hotspotActive })
            let snap = await supervisor.current()
            #expect(snap.warnings.map(\.kind) == [.hotspotActive])
            #expect(snap.warnings[0].message.contains("Instant Hotspot"))
        }

        @Test func bytesOnTheHotspotInterfaceThatSkipGreedAreCountedAndWarned() async throws {
            // The phone lists 172.20.10.1 as its own address; the Mac's default router on en5 is that address, so en5 faces the hotspot.
            let survey = [InterfaceSurveyEntry(name: "bridge100", index: 9, functionalType: "other", flags: ["up"], addresses: ["172.20.10.1/28"])]
            let phone = try await LanPhone.start(surveyInterfaces: survey)
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [.init(deviceID: 1, udid: fakeUDID)])
            defer { mux.stop() }
            let counters = FakeCounters()
            counters.set("en5", 0)
            counters.growBy("en5", perRead: 2 << 20)
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let options = lanOptions(
                store: PairingStore(directory: dir), routers: [LinkCandidate(host: "172.20.10.1", interface: "en5", origin: .defaultRouter)],
                counters: counters, enabled: false, monitorBypass: true
            )
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: options))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            #expect(await reaches(supervisor, timeout: 15) { $0.lan.bypassedBytes >= (4 << 20) })
            let snap = await supervisor.current()
            #expect(snap.link == .usb)
            #expect(snap.lan.hotspotInterfaces == ["en5"])
            #expect(snap.warnings.contains { $0.kind == .hotspotBypass })
            #expect(snap.warnings.first { $0.kind == .hotspotBypass }?.message.contains("MB bypassed Greed in the last 10 min") == true)
            #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("pairing.json").path), "bypass monitoring alone never stores a token")
        }

        @Test func theUsbOnlyDefaultsChangeNothing() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.state == .ready })
            let snap = await supervisor.current()
            #expect(snap.link == .usb)
            #expect(snap.lan == .disabled)
            #expect(snap.warnings.isEmpty)
        }
    }
}
