import Foundation
import GreedProtocol
import GreedProxy
import GreedTestSupport
import Testing

@testable import GreedLink

/// The wait is long because a loaded CI runner took close to 20 s to reach states this takes well under a second to
/// reach elsewhere. Nothing these tests assert is about speed, and a passing wait returns as soon as it is true.
private func reaches(_ supervisor: LinkSupervisor, timeout: Double = 30, _ predicate: @Sendable @escaping (LinkSnapshot) -> Bool) async -> Bool {
    await waitUntil(timeout: timeout) { predicate(await supervisor.current()) }
}

/// Like `reaches`, and also returns the snapshot read last, as text, so a failed wait can say what the link was doing.
private func reachesDescribed(
    _ supervisor: LinkSupervisor, timeout: Double = 30, _ predicate: @Sendable @escaping (LinkSnapshot) -> Bool
) async -> (reached: Bool, last: String) {
    let last = Locked<String>("no snapshot was read")
    let reached = await waitUntil(timeout: timeout) {
        let snapshot = await supervisor.current()
        last.withLock { $0 = describeLink(snapshot) }
        return predicate(snapshot)
    }
    return (reached, last.withLock { $0 })
}

/// The fields of a snapshot that say why the LAN leg or the cable is in the state it is in.
private func describeLink(_ s: LinkSnapshot) -> String {
    "link \(s.link), state \(s.state), detail \(s.detail ?? "-"), lan error \(s.lan.lastError ?? "-"), "
        + "lan candidate \(s.lan.activeCandidate ?? "-"), paired \(s.lan.paired), usbmux reachable \(s.usbmuxReachable), "
        + "usb silent \(s.usbSilent) (\(s.usbSilentDetail ?? "-")), at connection limit \(s.phoneAtConnectionLimit), fast reject \(s.forwarder.fastReject)"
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

private func configuration(
    _ mux: FakeUsbmuxd, lan: LanOptions, usbRecheckInterval: Double = 15, silenceDeadline: Double = 0.6, probeDeadline: Double = 3,
    unhealthyBackoff: [Double] = [0.05, 0.1], idleInterval: Double = 0.3, networkChanges: (@Sendable () -> AsyncStream<Void>)? = nil,
    networkSettle: Double = 0.05, offNetworkInterval: Double = 3600
) -> LinkConfiguration {
    LinkConfiguration(
        usbmux: UsbmuxClient(socketPath: mux.socketPath), forwarderPort: 0, healthyInterval: 0.2, unhealthyBackoff: unhealthyBackoff, idleInterval: idleInterval,
        silenceDeadline: silenceDeadline, probeDeadline: probeDeadline, lan: lan, usbRecheckInterval: usbRecheckInterval,
        networkChanges: networkChanges, networkSettle: networkSettle, offNetworkInterval: offNetworkInterval
    )
}

/// Wraps the options' discovery so each LAN cycle is counted and timed, and `candidates` picks what that cycle finds from
/// its 1-based number. A cycle runs discovery once for as long as no LAN link is active, which is the case under test.
private func counting(_ options: LanOptions, candidates: @escaping @Sendable (Int) -> [LinkCandidate] = { _ in [] }) -> (LanOptions, Locked<[ContinuousClock.Instant]>) {
    let starts = Locked<[ContinuousClock.Instant]>([])
    var o = options
    o.discovery = { _, _ in
        let n = starts.withLock { $0.append(.now); return $0.count }
        return LanDiscovery(sources: [StaticSource(list: candidates(n))], table: StaticTable(list: []), allowLoopback: true)
    }
    return (o, starts)
}

/// Waits until usbmuxd has been heard from and the one wake-up it causes (300 ms later) has fired.
private func usbmuxSettled(_ supervisor: LinkSupervisor) async {
    _ = await waitUntil(timeout: 30) { await supervisor.current().usbmuxReachable }
    try? await Task.sleep(for: .milliseconds(500))
}

/// The number of LAN cycles once the count has stopped moving for two seconds. With an idle interval of an hour, a count
/// that has stopped means the quick retries are spent. A count that never stops is returned after 30 seconds as it is.
private func settledCycles(_ supervisor: LinkSupervisor, _ starts: Locked<[ContinuousClock.Instant]>) async -> Int {
    await usbmuxSettled(supervisor)
    var last = starts.withLock { $0.count }
    var since = ContinuousClock.now
    let deadline = ContinuousClock.now + .seconds(30)
    while ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(50))
        let now = starts.withLock { $0.count }
        if now != last {
            last = now
            since = .now
        } else if now > 0, since.duration(to: .now) >= .seconds(2) {
            return now
        }
    }
    return last
}

/// Every snapshot the supervisor publishes, in order. A subscriber's stream keeps only the newest and can skip states.
private func recordPublished(_ supervisor: LinkSupervisor) async -> Locked<[LinkSnapshot]> {
    let seen = Locked<[LinkSnapshot]>([])
    await supervisor.observePublishedForTesting { snapshot in seen.withLock { $0.append(snapshot) } }
    return seen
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
            // From here on every published state counts; the start-up ones (nothing known yet) do not.
            let seen = await recordPublished(supervisor)

            mux.attach(.init(deviceID: 1, udid: fakeUDID))
            #expect(await reaches(supervisor) { $0.usbSilent })
            let during = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello")
            #expect(during.exitCode == 0)

            #expect(await waitUntil { seen.withLock { $0.contains { $0.devices.count == 1 } } }, "the attach was published")
            let all = seen.withLock { $0 }
            #expect(!all.contains { $0.link == .usb }, "no snapshot may show the silent cable as the link")
            #expect(!all.contains { $0.state != .ready }, "the phone was reachable the whole time")
            #expect(!all.contains { $0.forwarder.fastReject })
        }

        @Test func aClientHeldThroughAFirstPassLongerThanTheOldLimitStillGoesToTheLan() async throws {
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
            // The first wait (2 s) and a silent cable (6 s) take longer than the old fixed 5 s hold before the LAN is even tried.
            let supervisor = LinkSupervisor(
                configuration: configuration(mux, lan: lanOptions(store: store, candidates: [phone.candidate()]), silenceDeadline: 6, probeDeadline: 8)
            )
            let seen = await recordPublished(supervisor)
            let port = try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            let early = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello", maxTime: 40)
            #expect(early.exitCode == 0, "the client must wait for the verdict, not be dialled into the silent cable")
            #expect(early.seconds > 5, "the first pass was supposed to outlast the old limit, but the client was served after \(early.seconds) s")
            #expect(await supervisor.current().link == .lan)
            #expect(!seen.withLock { $0 }.contains { $0.link == .usb }, "no route is committed to the cable before it has answered")
        }

        @Test func aStopDuringALanCycleLeavesNoRouteBehind() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            var options = lanOptions(store: store, candidates: [phone.candidate()])
            let entered = Locked(false)
            let release = DispatchSemaphore(value: 0)
            let candidate = phone.candidate()
            options.discovery = { _, _ in
                entered.withLock { $0 = true }
                _ = release.wait(timeout: .now() + 20)
                return LanDiscovery(sources: [StaticSource(list: [candidate])], table: StaticTable(list: []), allowLoopback: true)
            }
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: options))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            #expect(await waitUntil(timeout: 15) { entered.withLock { $0 } })
            await supervisor.stop()
            release.signal()
            // The cycle finds the phone after the stop. Nothing of it may reach the state the stop reset.
            #expect(!(await waitUntil(timeout: 1.5) { let s = await supervisor.current(); return s.link != .none || s.lastProbeAt != nil }))
        }

        @Test func oneLanMissDoesNotHandTheRouteToASilentCable() async throws {
            let phone = try await LanPhone.start()
            let mux = try phone.fakeMux(devices: [.init(deviceID: 1, udid: fakeUDID)])
            defer { mux.stop() }
            mux.faults.acceptThenSilent = true
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: lanOptions(store: store, candidates: [phone.candidate()])))
            let seen = await recordPublished(supervisor)
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.link == .lan && $0.state == .ready && $0.usbSilent })

            let before = seen.withLock { $0.count }
            await phone.stop()
            #expect(await reaches(supervisor) { $0.link == .usb })
            let after = Array(seen.withLock { $0 }.dropFirst(before))
            // The first miss is still the LAN's: kept as the link, with its own status and the miss noted.
            let miss = after.firstIndex { $0.link == .lan && $0.lan.lastError != nil }
            let handOver = after.firstIndex { $0.link == .usb }
            #expect(miss != nil, "a single LAN miss must be published while the LAN is still the link")
            if let miss, let handOver {
                #expect(miss < handOver)
                #expect(after[miss].state == .ready && !after[miss].forwarder.fastReject)
                #expect(after[miss].lan.paired && after[miss].usbSilent)
            }
            #expect(!after.prefix { $0.link != .usb }.contains { $0.state != .ready }, "the LAN's state holds until its hysteresis ends")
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
            // Three failed probes in a row leave the ready state on the LAN; the link is gone, not "never there".
            #expect(await reaches(supervisor) { $0.link == .none && $0.state != .ready })
            let snap = await supervisor.current()
            #expect(snap.forwarder.fastReject)
            #expect(snap.lan.lastError != nil)
        }

        /// The snapshots published after the first `count`.
        private static func misses(_ seen: Locked<[LinkSnapshot]>, after count: Int) -> [LinkSnapshot] {
            Array(seen.withLock { $0 }.dropFirst(count))
        }

        @Test func aLanOnlyLinkSurvivesTwoMissedChecksAndIsLostOnTheThird() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let front = try await LanFront(upstreamPort: phone.port, token: phone.token, instanceID: phone.instanceID)
            defer { front.stop() }
            let lan = lanOptions(store: store, candidates: [LinkCandidate(host: "::1", interface: nil, origin: .manual, port: front.port)])
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: lan))
            let seen = await recordPublished(supervisor)
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.link == .lan && $0.state == .ready })

            let before = seen.withLock { $0.count }
            front.set(.drop)
            #expect(await reaches(supervisor) { $0.link == .none && $0.state != .ready })
            let after = Self.misses(seen, after: before)
            let lost = try #require(after.firstIndex { $0.link != .lan })
            let held = after[..<lost].filter { $0.lan.lastError != nil }
            #expect(Set(held.compactMap(\.lastProbeAt)).count == 2, "two missed checks are published before the third ends the link")
            #expect(held.allSatisfy { $0.link == .lan && $0.state == .ready && !$0.forwarder.fastReject })
            #expect(after[lost].link == .none && after[lost].state != .ready && after[lost].forwarder.fastReject)
        }

        /// Loses a working LAN-only link, with discovery either still listing the phone's address or listing nothing, and
        /// returns the states published from then on. The switch is flipped before the front drops, and discovery is not
        /// consulted while the link answers, so no timing decides the outcome.
        private static func lostLinkStates(networkGone: Bool) async throws -> [PhoneState] {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            let front = try await LanFront(upstreamPort: phone.port, token: phone.token, instanceID: phone.instanceID)
            defer { front.stop() }
            // A router candidate is dialled at the port the pairing names, so that is the front's.
            let paired = phone.pairing
            try store.save(PairRecord(instanceID: paired.instanceID, token: paired.token, port: front.port, addresses: []))
            let here = Locked(true)
            let listed = LinkCandidate(host: "::1", interface: nil, origin: .defaultRouter, port: front.port)
            let (lan, _) = counting(lanOptions(store: store, candidates: [listed])) { _ in here.withLock { $0 } ? [listed] : [] }
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: lan))
            let seen = await recordPublished(supervisor)
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.link == .lan && $0.state == .ready })

            let before = seen.withLock { $0.count }
            here.withLock { $0 = !networkGone }
            front.set(.drop)
            let wanted: PhoneState = networkGone ? .offNetwork : .phoneSuspended
            #expect(await reaches(supervisor) { $0.link == .none && $0.state == wanted })
            return Array(seen.withLock { $0 }.dropFirst(before)).map(\.state)
        }

        @Test func aLostLinkOnTheSameNetworkIsAPhoneThatIsNotAnswering() async throws {
            let states = try await Self.lostLinkStates(networkGone: false)
            #expect(!states.contains(.offNetwork))
        }

        @Test func aLostLinkWithNoNetworkLeftIsOffTheNetwork() async throws {
            let states = try await Self.lostLinkStates(networkGone: true)
            #expect(!states.contains(.phoneSuspended))
        }

        @Test func oneMissedLanCheckFollowedByAnAnswerNeverPublishesALostLink() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let front = try await LanFront(upstreamPort: phone.port, token: phone.token, instanceID: phone.instanceID)
            defer { front.stop() }
            let lan = lanOptions(store: store, candidates: [LinkCandidate(host: "::1", interface: nil, origin: .manual, port: front.port)])
            // A second between missed checks: the test has to put the front back before the third miss, and with the
            // usual 50 and 100 ms a test thread that stalls for a quarter of a second loses that race.
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: lan, unhealthyBackoff: [1, 1]))
            let seen = await recordPublished(supervisor)
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.link == .lan && $0.state == .ready })

            let before = seen.withLock { $0.count }
            front.set(.drop)
            let missed = await reachesDescribed(supervisor) { $0.lan.lastError != nil }
            #expect(missed.reached, "no missed check was published; last seen: \(missed.last)")
            front.set(.forward)
            let answered = await reachesDescribed(supervisor) { $0.lan.lastError == nil && $0.link == .lan }
            #expect(answered.reached, "the check never answered again; last seen: \(answered.last)")
            // A few more healthy cycles, so a late bad publish would show.
            let mark = await supervisor.current().lastProbeAt
            #expect(await reaches(supervisor) { $0.lastProbeAt != mark })
            let after = Self.misses(seen, after: before)
            #expect(!after.isEmpty)
            #expect(
                after.allSatisfy { $0.link == .lan && $0.state == .ready && !$0.forwarder.fastReject },
                "first bad publish of \(after.count): \(after.first { !($0.link == .lan && $0.state == .ready && !$0.forwarder.fastReject) }.map(describeLink) ?? "-")"
            )
        }

        @Test func anOldPhoneAtItsConnectionCapIsServingNotMissedAndTheSnapshotSaysSo() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let front = try await LanFront(upstreamPort: phone.port, token: phone.token, instanceID: phone.instanceID)
            defer { front.stop() }
            var lan = lanOptions(store: store, candidates: [LinkCandidate(host: "::1", interface: nil, origin: .manual, port: front.port)])
            lan.connectTimeout = 1
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: lan))
            let seen = await recordPublished(supervisor)
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.link == .lan && $0.state == .ready && !$0.phoneAtConnectionLimit })

            let before = seen.withLock { $0.count }
            front.set(.oldPhoneAtCapacity)
            #expect(await reaches(supervisor) { $0.phoneAtConnectionLimit })
            // Well past the three misses a silent phone would be allowed.
            let first = await supervisor.current().lastProbeAt
            var probes = Set<Date>()
            #expect(await waitUntil(timeout: 20) {
                if let at = await supervisor.current().lastProbeAt, at != first { probes.insert(at) }
                return probes.count >= 6
            })
            let published = Self.misses(seen, after: before)
            let full = published.filter(\.phoneAtConnectionLimit)
            #expect(!full.isEmpty)
            #expect(
                published.allSatisfy { $0.link == .lan && $0.state == .ready && !$0.forwarder.fastReject },
                "first bad publish of \(published.count): \(published.first { !($0.link == .lan && $0.state == .ready && !$0.forwarder.fastReject) }.map(describeLink) ?? "-")"
            )
            #expect(full.allSatisfy { $0.lan.lastError == nil })

            front.set(.forward)
            #expect(await reaches(supervisor) { $0.link == .lan && $0.state == .ready && !$0.phoneAtConnectionLimit })
        }

        @Test func aFullOldPhoneRevivesALinkThatWasAlreadyLost() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let front = try await LanFront(upstreamPort: phone.port, token: phone.token, instanceID: phone.instanceID)
            defer { front.stop() }
            var lan = lanOptions(store: store, candidates: [LinkCandidate(host: "::1", interface: nil, origin: .manual, port: front.port)])
            lan.connectTimeout = 1
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: lan))
            defer { Task { await supervisor.stop() } }
            try await supervisor.start()
            #expect(await reaches(supervisor) { $0.link == .lan && $0.state == .ready })
            // Three misses give the link up, which clears the route and the kept status.
            front.set(.drop)
            #expect(await reaches(supervisor) { $0.link == .none && $0.state != .ready && $0.forwarder.fastReject })
            front.set(.oldPhoneAtCapacity)
            #expect(await reaches(supervisor) { $0.link == .lan && $0.phoneAtConnectionLimit && !$0.forwarder.fastReject })
            front.set(.forward)
            #expect(await reaches(supervisor) { $0.link == .lan && $0.state == .ready && !$0.phoneAtConnectionLimit && $0.phone != nil })
        }

        @Test func aFullOldPhoneIsFoundOnAFreshStart() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let front = try await LanFront(upstreamPort: phone.port, token: phone.token, instanceID: phone.instanceID)
            defer { front.stop() }
            var lan = lanOptions(store: store, candidates: [LinkCandidate(host: "::1", interface: nil, origin: .manual, port: front.port)])
            lan.connectTimeout = 1
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: lan))
            defer { Task { await supervisor.stop() } }
            front.set(.oldPhoneAtCapacity)
            try await supervisor.start()
            #expect(await reaches(supervisor) { $0.link == .lan && $0.phoneAtConnectionLimit && !$0.forwarder.fastReject })
            front.set(.forward)
            #expect(await reaches(supervisor) { $0.link == .lan && $0.state == .ready && !$0.phoneAtConnectionLimit && $0.phone != nil })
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

        // MARK: A first LAN miss is retried quickly, a few times

        @Test func theQuickRetryBudgetSpendsOneTryPerStepAndOnlyARearmRefillsIt() {
            var budget = QuickRetryBudget(steps: [0.5, 1, 2])
            #expect(budget.next() == 0.5)
            #expect(budget.next() == 1)
            #expect(budget.next() == 2)
            #expect(budget.next() == nil)
            #expect(budget.next() == nil)
            budget.rearm()
            #expect(budget.next() == 0.5)
            var none = QuickRetryBudget(steps: [])
            #expect(none.next() == nil)
        }

        @Test func aFirstLanMissWithAPairingIsRetriedAtTheBackoffNotAfterTheIdleInterval() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            // The first cycle finds nothing, as when the Wi-Fi is still coming up; the second finds the phone.
            let candidate = phone.candidate()
            let (options, starts) = counting(lanOptions(store: store), candidates: { $0 >= 2 ? [candidate] : [] })
            // The idle interval is an hour, so only a quick retry can get the second cycle to run.
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: options, unhealthyBackoff: [0.05, 0.05], idleInterval: 3600))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            #expect(await reaches(supervisor, timeout: 15) { $0.link == .lan && $0.state == .ready })
            #expect(starts.withLock { $0.count } == 2)
        }

        @Test func anAbsentPhoneIsTriedOncePlusOneRetryPerBackoffStepThenLeftAlone() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let backoff = [0.02, 0.02, 0.02]
            let (options, starts) = counting(lanOptions(store: store))
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: options, unhealthyBackoff: backoff, idleInterval: 3600))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            let tries = 1 + backoff.count
            let settled = await settledCycles(supervisor, starts)
            // One round of tries. Two when usbmuxd was heard from late on a slow machine: its wake-up then lands after the
            // first round and, being a signal, gives the tries back once.
            #expect(settled == tries || settled == 2 * tries, "\(settled) cycles")
            try await Task.sleep(for: .milliseconds(1500))
            #expect(starts.withLock { $0.count } == settled, "after the budget the idle interval rules")
            #expect(await supervisor.current().state == .noDevice)
        }

        @Test func aWaitThatRunsOutDoesNotRefillTheBudget() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let idle = 0.5
            let (options, starts) = counting(lanOptions(store: store))
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: options, unhealthyBackoff: [0.02, 0.02, 0.02], idleInterval: idle))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            // Once usbmuxd's wake-up is behind us at most one round (a try and three retries) is left. Every cycle after
            // that follows an idle wait that ran out, so it starts a full idle interval after the one before (a lower bound
            // only: a slow machine lengthens it).
            await usbmuxSettled(supervisor)
            let from = starts.withLock { $0.count } + 5
            #expect(await waitUntil(timeout: 30) { starts.withLock { $0.count } >= from + 3 })
            let seen = starts.withLock { $0 }
            guard seen.count >= from + 3 else { return }
            for i in from..<(from + 3) {
                let gap = seen[i - 1].duration(to: seen[i])
                #expect(gap >= .seconds(idle * 0.9), "cycle \(i + 1) came \(gap) after cycle \(i)")
            }
        }

        @Test(arguments: ["probeNow", "noteWake"]) func aSignalGivesTheBudgetBackAndOnlyOnce(signal: String) async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let backoff = [0.02, 0.02, 0.02]
            let tries = 1 + backoff.count
            let (options, starts) = counting(lanOptions(store: store))
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: options, unhealthyBackoff: backoff, idleInterval: 3600))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            // The loop is in its idle wait once the count has stopped, so the signal cannot land in the middle of a round.
            let before = await settledCycles(supervisor, starts)
            #expect(before >= tries)
            if signal == "probeNow" { await supervisor.probeNow() } else { await supervisor.noteWake() }
            #expect(await waitUntil(timeout: 15) { starts.withLock { $0.count } >= before + tries })
            try await Task.sleep(for: .milliseconds(1500))
            #expect(starts.withLock { $0.count } == before + tries, "one signal, one more round")
        }

        @Test func aMacThatIsNotPairedGetsNoQuickRetries() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            let candidate = phone.candidate()
            let (options, starts) = counting(lanOptions(store: store), candidates: { _ in [candidate] })
            let supervisor = LinkSupervisor(configuration: configuration(mux, lan: options, unhealthyBackoff: [0.02, 0.02, 0.02], idleInterval: 3600))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            #expect(await reaches(supervisor, timeout: 15) { $0.lan.lastError?.contains("not paired") == true })
            // The pairing arrives while the loop sits in its idle wait. Quick retries would find it within a fraction of a second.
            try store.save(phone.pairing)
            try await Task.sleep(for: .milliseconds(1500))
            #expect(starts.withLock { $0.count } == 0)
            #expect(await supervisor.current().link == .none)
            // The idle wait is cut short by a signal, and then the phone is found.
            await supervisor.probeNow()
            #expect(await reaches(supervisor, timeout: 15) { $0.link == .lan && $0.state == .ready })
        }

        // MARK: The Mac's network changing

        @Test func aNetworkChangeWakesAnIdleLoopForOneRoundOfTries() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let backoff = [0.02, 0.02, 0.02]
            let tries = 1 + backoff.count
            let (changes, cont) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            let (options, starts) = counting(lanOptions(store: store))
            let supervisor = LinkSupervisor(configuration: configuration(
                mux, lan: options, unhealthyBackoff: backoff, idleInterval: 3600, networkChanges: { changes }
            ))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            let before = await settledCycles(supervisor, starts)
            let yielded = ContinuousClock.now
            cont.yield(())
            #expect(await waitUntil(timeout: 15) { starts.withLock { $0.count } >= before + tries })
            try await Task.sleep(for: .milliseconds(1500))
            #expect(starts.withLock { $0.count } == before + tries, "one change, one more round")
            // The settle time (0.05 s) comes first, so the first new cycle cannot start sooner (a lower bound only).
            let seen = starts.withLock { $0 }
            #expect(seen.count > before, "the change started a round")
            if seen.count > before { #expect(yielded.duration(to: seen[before]) >= .seconds(0.05 * 0.9)) }
        }

        @Test func aBurstOfNetworkChangesWakesTheLoopOnce() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let backoff = [0.02, 0.02, 0.02]
            let tries = 1 + backoff.count
            let (changes, cont) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            let (options, starts) = counting(lanOptions(store: store))
            // A long settle, so a test thread that stalls does not split the burst.
            let supervisor = LinkSupervisor(configuration: configuration(
                mux, lan: options, unhealthyBackoff: backoff, idleInterval: 3600, networkChanges: { changes }, networkSettle: 1.5
            ))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            let before = await settledCycles(supervisor, starts)
            for _ in 0..<20 { cont.yield(()) }
            #expect(await waitUntil(timeout: 30) { starts.withLock { $0.count } >= before + tries })
            try await Task.sleep(for: .milliseconds(2500))
            #expect(starts.withLock { $0.count } == before + tries, "twenty changes, one more round")
        }

        /// A working LAN-only link that is then lost with the Mac's network gone (the phone's address is no longer a
        /// candidate), run until the published state is `.offNetwork`. `back` puts the network and the phone back.
        private static func offTheNetwork(
            networkChanges: (@Sendable () -> AsyncStream<Void>)?, backoff: [Double] = [0.05, 0.1], offNetworkInterval: Double,
            _ body: (LinkSupervisor, Locked<[ContinuousClock.Instant]>, _ back: @Sendable () -> Void) async throws -> Void
        ) async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            let front = try await LanFront(upstreamPort: phone.port, token: phone.token, instanceID: phone.instanceID)
            defer { front.stop() }
            let paired = phone.pairing
            try store.save(PairRecord(instanceID: paired.instanceID, token: paired.token, port: front.port, addresses: []))
            let here = Locked(true)
            let listed = LinkCandidate(host: "::1", interface: nil, origin: .defaultRouter, port: front.port)
            let (lan, starts) = counting(lanOptions(store: store, candidates: [listed])) { _ in here.withLock { $0 } ? [listed] : [] }
            let supervisor = LinkSupervisor(configuration: configuration(
                mux, lan: lan, unhealthyBackoff: backoff, networkChanges: networkChanges, offNetworkInterval: offNetworkInterval
            ))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.link == .lan && $0.state == .ready })
            here.withLock { $0 = false }
            front.set(.drop)
            #expect(await reaches(supervisor) { $0.link == .none && $0.state == .offNetwork })
            try await body(supervisor, starts) {
                here.withLock { $0 = true }
                front.set(.forward)
            }
        }

        @Test func offTheNetworkWithASourceTheLoopWaitsTheOffNetworkIntervalBetweenChecks() async throws {
            let (changes, _) = AsyncStream.makeStream(of: Void.self)
            let interval = 0.6
            try await Self.offTheNetwork(networkChanges: { changes }, offNetworkInterval: interval) { supervisor, starts, _ in
                let from = starts.withLock { $0.count }
                // Two quick retries come first (one per back-off step); every check after them follows a full interval.
                #expect(await waitUntil(timeout: 30) { starts.withLock { $0.count } >= from + 6 })
                let seen = starts.withLock { $0 }
                guard seen.count >= from + 6 else { return }
                for i in (from + 4)..<(from + 6) {
                    let gap = seen[i - 1].duration(to: seen[i])
                    #expect(gap >= .seconds(interval * 0.9), "check \(i + 1) came \(gap) after check \(i)")
                }
            }
        }

        @Test func aNetworkChangeBringsBackALinkThatWasLeftBehindAtOnce() async throws {
            let (changes, cont) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            try await Self.offTheNetwork(networkChanges: { changes }, offNetworkInterval: 3600) { supervisor, starts, back in
                // The quick retries are spent once no cycle has started for two seconds; only the hour-long wait is left.
                var last = -1
                var since = ContinuousClock.now
                let giveUp = ContinuousClock.now + .seconds(30)
                while since.duration(to: .now) < .seconds(2), ContinuousClock.now < giveUp {
                    try await Task.sleep(for: .milliseconds(50))
                    let now = starts.withLock { $0.count }
                    if now != last { last = now; since = .now }
                }
                back()
                cont.yield(())
                // With nothing else to end the wait, an hour would pass first.
                #expect(await reaches(supervisor, timeout: 15) { $0.link == .lan && $0.state == .ready })
            }
        }

        @Test func aFirstMissOffTheNetworkKeepsTheBackOffUntilTheStateIsPublished() async throws {
            let (changes, _) = AsyncStream.makeStream(of: Void.self)
            // One back-off step, fewer than the misses the tracker needs: the pass after the quick retry has the state
            // still unpublished, and must not take the long wait. The helper returns once `.offNetwork` is published,
            // which with an hour-long wait would not happen.
            try await Self.offTheNetwork(networkChanges: { changes }, backoff: [0.02], offNetworkInterval: 3600) { _, _, _ in }
        }

        @Test func aNetworkChangeDoesNotSendAProbeToASilentCableButProbeNowDoes() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [.init(deviceID: 1, udid: fakeUDID)])
            defer { mux.stop() }
            mux.faults.acceptThenSilent = true
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(phone.pairing)
            let (changes, cont) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            let supervisor = LinkSupervisor(configuration: configuration(
                mux, lan: lanOptions(store: store, candidates: [phone.candidate()]), usbRecheckInterval: 3600, networkChanges: { changes }
            ))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.link == .lan && $0.state == .ready && $0.usbSilent })

            // The wake-up that usbmuxd's first report schedules lands during the first silent probe and makes the pass after
            // it re-probe the cable once. That probe is not what this test is about, and it must meet the silent cable: the
            // cable's fate is fixed when the connect arrives, so the cable is only changed after that connect has.
            _ = await waitUntil(timeout: 2) { mux.counters.connects >= 2 }

            // The cable would answer now, but the failure it gave is remembered for an hour.
            mux.faults.acceptThenSilent = false
            try await Task.sleep(for: .milliseconds(1000))
            let connectsBefore = mux.counters.connects
            cont.yield(())
            try await Task.sleep(for: .milliseconds(3000))
            let after = await supervisor.current()
            #expect(
                after.link == .lan && after.usbSilent,
                "a network change must not re-probe the cable; \(describeLink(after)); usbmux connects \(mux.counters.connects)"
            )
            #expect(mux.counters.connects == connectsBefore, "the network change dialled the cable")

            await supervisor.probeNow()
            #expect(await reaches(supervisor, timeout: 15) { $0.link == .usb && $0.state == .ready && !$0.usbSilent })
        }

        @Test func offTheNetworkWithoutASourceTheBackOffIsUnchanged() async throws {
            try await Self.offTheNetwork(networkChanges: nil, backoff: [0.02, 0.02], offNetworkInterval: 3600) { supervisor, starts, _ in
                let from = starts.withLock { $0.count }
                // Only the back-off can produce these: the interval for the long wait is an hour.
                #expect(await waitUntil(timeout: 30) { starts.withLock { $0.count } >= from + 5 })
            }
        }

        @Test func aSourceThatEndsGivesTheBackOffBack() async throws {
            let (changes, cont) = AsyncStream.makeStream(of: Void.self)
            try await Self.offTheNetwork(networkChanges: { changes }, backoff: [0.02, 0.02], offNetworkInterval: 3600) { supervisor, starts, _ in
                // The quick retries are used up, and the loop is in the long wait, when the stream ends.
                try await Task.sleep(for: .milliseconds(2500))
                cont.finish()
                let from = starts.withLock { $0.count }
                #expect(await waitUntil(timeout: 30) { starts.withLock { $0.count } >= from + 5 })
            }
        }

        @Test func stoppingEndsTheNetworkStreamAndEveryStartAsksForANewOne() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let mux = try phone.fakeMux(devices: [])
            defer { mux.stop() }
            let dir = try temporaryDirectory("sup")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            let made = Locked(0)
            let ended = Locked(0)
            let source: @Sendable () -> AsyncStream<Void> = {
                made.withLock { $0 += 1 }
                let (stream, cont) = AsyncStream.makeStream(of: Void.self)
                cont.onTermination = { _ in ended.withLock { $0 += 1 } }
                return stream
            }
            let supervisor = LinkSupervisor(configuration: configuration(
                mux, lan: lanOptions(store: store, enabled: false), networkChanges: source
            ))
            try await supervisor.start()
            #expect(await waitUntil(timeout: 30) { made.withLock { $0 } == 1 })
            await supervisor.stop()
            #expect(await waitUntil(timeout: 30) { ended.withLock { $0 } == 1 })
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await waitUntil(timeout: 30) { made.withLock { $0 } == 2 })
        }

        @Test func nothingWatchesTheNetworkByDefault() {
            #expect(LinkConfiguration().networkChanges == nil)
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
