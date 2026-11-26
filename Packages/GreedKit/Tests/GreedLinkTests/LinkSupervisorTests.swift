import Foundation
import GreedProtocol
import GreedTestSupport
import Testing

@testable import GreedLink

private func reaches(_ supervisor: LinkSupervisor, timeout: Double = 10, _ predicate: @Sendable @escaping (LinkSnapshot) -> Bool) async -> Bool {
    await waitUntil(timeout: timeout) { predicate(await supervisor.current()) }
}

extension LinkTests {
    @Suite struct LinkSupervisorTests {
        @Test func soleDeviceIsSelectedAndProbedToReady() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            let port = try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            #expect(await reaches(supervisor) { $0.state == .ready })
            let snap = await supervisor.current()
            #expect(snap.selectedUDID == fakeUDID)
            #expect(snap.devices.count == 1)
            #expect(snap.usbmuxReachable)
            #expect(snap.phone?.instanceID == rig.phone.instanceID)
            #expect(snap.isSimulator)
            #expect(snap.forwarder.port == port)
            #expect(!snap.forwarder.fastReject)
            #expect(snap.lastProbeMilliseconds != nil)
        }

        @Test func trafficFlowsThroughTheSupervisedForwarder() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            let port = try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.state == .ready })
            let result = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello")
            #expect(result.exitCode == 0)
        }

        @Test func noDeviceThenAttachThenDetach() async throws {
            let rig = try await Rig.make(devices: [])
            defer { Task { await rig.stop() } }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            #expect(await reaches(supervisor) { $0.state == .noDevice && $0.usbmuxReachable })
            #expect(await supervisor.current().forwarder.fastReject)

            rig.mux.attach(.init(deviceID: 1, udid: fakeUDID))
            #expect(await reaches(supervisor) { $0.state == .ready })
            #expect(await !supervisor.current().forwarder.fastReject)

            rig.mux.detach(deviceID: 1)
            #expect(await reaches(supervisor) { $0.state == .noDevice })
            let snap = await supervisor.current()
            #expect(snap.phone == nil)
            #expect(snap.forwarder.fastReject)

            rig.mux.attach(.init(deviceID: 2, udid: fakeUDID))
            #expect(await reaches(supervisor) { $0.state == .ready })
        }

        @Test func twoDevicesAskTheUserThenRememberTheChoice() async throws {
            let rig = try await Rig.make(devices: [
                .init(deviceID: 1, udid: fakeUDID), .init(deviceID: 2, udid: otherUDID),
            ])
            defer { Task { await rig.stop() } }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            #expect(await reaches(supervisor) { $0.devices.count == 2 })
            var snap = await supervisor.current()
            #expect(snap.needsDeviceChoice)
            #expect(snap.selectedUDID == nil)
            #expect(snap.state != .ready)

            await supervisor.selectDevice(udid: otherUDID)
            #expect(await reaches(supervisor) { $0.state == .ready })
            snap = await supervisor.current()
            #expect(!snap.needsDeviceChoice)
            #expect(snap.selectedUDID == otherUDID)
            #expect(rig.mux.connectRequests.last?.deviceID == 2)
        }

        @Test func aStatusIsNotKeptForAnotherPhoneAfterTheSelectionChanges() async throws {
            let rig = try await Rig.make(devices: [
                .init(deviceID: 1, udid: fakeUDID), .init(deviceID: 2, udid: otherUDID),
            ])
            defer { Task { await rig.stop() } }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration(preferredUDID: fakeUDID))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.state == .ready })
            let first = await supervisor.current()
            #expect(first.phone != nil && first.phoneUDID == fakeUDID)

            // The second phone has its app closed. The first phone's status must not follow the selection, not even for the
            // moment before the second phone has been probed, and not while one failed probe is still forgiven.
            rig.mux.unmapPort(phonePort: Wire.phoneProxyPort)
            await supervisor.selectDevice(udid: otherUDID)
            var snap = await supervisor.current()
            #expect(snap.selectedUDID == otherUDID)
            #expect(snap.phone == nil, "the first phone's status was carried over to the second")
            #expect(snap.phoneUDID == nil)
            #expect(await waitUntil(timeout: 5) { rig.mux.connectRequests.contains { $0.deviceID == 2 } })
            for _ in 0..<20 {
                snap = await supervisor.current()
                #expect(snap.phone == nil && snap.phoneUDID != otherUDID)
                try await Task.sleep(for: .milliseconds(15))
            }
        }

        @Test func storedUDIDWinsAndAnAbsentOneMeansNoDevice() async throws {
            let rig = try await Rig.make(devices: [
                .init(deviceID: 1, udid: fakeUDID), .init(deviceID: 2, udid: otherUDID),
            ])
            defer { Task { await rig.stop() } }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration(preferredUDID: otherUDID))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.state == .ready })
            #expect(await supervisor.current().selectedUDID == otherUDID)

            // A stored device that is not attached is never swapped for a different one.
            let absent = LinkSupervisor(configuration: rig.supervisorConfiguration(preferredUDID: "00000000-NOTHERE"))
            try await absent.start()
            defer { Task { await absent.stop() } }
            #expect(await reaches(absent) { $0.devices.count == 2 && $0.state == .noDevice })
        }

        @Test func stoppedAppBecomesAppNotListeningThenRecovers() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            let port = try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.state == .ready })

            rig.mux.unmapPort(phonePort: Wire.phoneProxyPort)
            #expect(await reaches(supervisor) { $0.state == .appNotListening })
            #expect(await supervisor.current().forwarder.fastReject)
            let rejected = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello", maxTime: 10)
            #expect(rejected.exitCode != 0)
            #expect(rejected.seconds < 3)

            rig.mux.mapPort(phonePort: Wire.phoneProxyPort, to: rig.phone.port)
            #expect(await reaches(supervisor) { $0.state == .ready })
            let ok = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello")
            #expect(ok.exitCode == 0)
        }

        @Test func silentPhoneBecomesPhoneSuspendedWithinItsDeadlines() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.state == .ready })

            rig.mux.faults.acceptThenSilent = true
            let started = Date()
            #expect(await reaches(supervisor, timeout: 10) { $0.state == .phoneSuspended })
            // two probes of 0.6 s silence plus the short backoff
            #expect(Date().timeIntervalSince(started) < 5)

            rig.mux.faults.acceptThenSilent = false
            #expect(await reaches(supervisor) { $0.state == .ready })
        }

        @Test func lockedPhoneShowsAsLockedOrUntrusted() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            rig.mux.faults.connectResult = 2
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.state == .lockedOrUntrusted })
        }

        @Test func hotspotKeepsTheForwarderOpen() async throws {
            var options = FakePhone.Options()
            options.hotspotActive = true
            let rig = try await Rig.make(phone: options)
            defer { Task { await rig.stop() } }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.state == .hotspotActive })
            #expect(await !supervisor.current().forwarder.fastReject)

            rig.phone.provider.setHotspotActive(false)
            #expect(await reaches(supervisor) { $0.state == .ready })
        }

        @Test func snapshotsStreamDeliversChanges() async throws {
            let rig = try await Rig.make(devices: [])
            defer { Task { await rig.stop() } }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            let stream = await supervisor.snapshots()
            let seen = Locked<[PhoneState]>([])
            let reader = Task { for await s in stream { seen.withLock { $0.append(s.state) } } }
            defer { reader.cancel() }
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            rig.mux.attach(.init(deviceID: 1, udid: fakeUDID))
            #expect(await waitUntil { seen.withLock { $0.contains(.ready) } })
            #expect(seen.withLock { $0.first } == .checking)
        }

        @Test func usbmuxDisappearingIsReportedAndRecovered() async throws {
            let path = FakeUsbmuxd.temporarySocketPath()
            let phone = try await FakePhone.start()
            defer { Task { await phone.stop() } }
            let mux = FakeUsbmuxd(socketPath: path, devices: [.init(deviceID: 1, udid: fakeUDID)], portMap: [Wire.phoneProxyPort: phone.port])
            try mux.start()
            var config = LinkConfiguration(
                usbmux: UsbmuxClient(socketPath: path), forwarderPort: 0, healthyInterval: 0.2, unhealthyBackoff: [0.05],
                idleInterval: 0.3, silenceDeadline: 0.6, probeDeadline: 3
            )
            config.preferredUDID = nil
            let supervisor = LinkSupervisor(configuration: config)
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await reaches(supervisor) { $0.state == .ready })

            mux.stop()
            #expect(await reaches(supervisor) { !$0.usbmuxReachable && $0.state == .noDevice })

            let back = FakeUsbmuxd(socketPath: path, devices: [.init(deviceID: 3, udid: fakeUDID)], portMap: [Wire.phoneProxyPort: phone.port])
            try back.start()
            defer { back.stop() }
            #expect(await reaches(supervisor, timeout: 15) { $0.usbmuxReachable && $0.state == .ready })
        }
    }
}
