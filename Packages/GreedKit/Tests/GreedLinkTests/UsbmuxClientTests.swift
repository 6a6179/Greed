import Foundation
import GreedProtocol
import GreedTestSupport
import Network
import Testing

@testable import GreedLink

extension LinkTests {
    @Suite struct UsbmuxClientTests {
        @Test func socketPathHonoursTheEnvironment() {
            #expect(UsbmuxClient.defaultSocketPath(environment: [:]) == "/var/run/usbmuxd")
            #expect(UsbmuxClient.defaultSocketPath(environment: ["GREED_USBMUXD_SOCKET": "/tmp/x.sock"]) == "/tmp/x.sock")
            #expect(UsbmuxClient.defaultSocketPath(environment: ["GREED_USBMUXD_SOCKET": ""]) == "/var/run/usbmuxd")
        }

        @Test func missingSocketIsReportedAsUnavailable() async {
            let client = UsbmuxClient(socketPath: "/tmp/greed-no-such-socket-\(UInt32.random(in: 0...UInt32.max))")
            await #expect(throws: UsbmuxError.self) { _ = try await client.listDevices() }
            do {
                _ = try await client.listDevices()
            } catch let error as UsbmuxError {
                guard case .socketUnavailable = error else { Issue.record("unexpected \(error)"); return }
            } catch {
                Issue.record("unexpected \(error)")
            }
        }

        @Test func listDevicesKeepsUSBOnly() async throws {
            let mux = FakeUsbmuxd(devices: [
                .init(deviceID: 1, udid: fakeUDID),
                .init(deviceID: 2, udid: otherUDID, connectionType: "Network"),
            ])
            try mux.start()
            defer { mux.stop() }
            let client = UsbmuxClient(socketPath: mux.socketPath)
            let usb = try await client.listDevices()
            #expect(usb.map(\.deviceID) == [1])
            #expect(usb.first?.serialNumber == fakeUDID)
            #expect(usb.first?.isUSB == true)
            let all = try await client.listDevices(includeNetwork: true)
            #expect(all.map(\.deviceID) == [1, 2])
        }

        @Test func emptyListIsAnEmptyList() async throws {
            let mux = FakeUsbmuxd()
            try mux.start()
            defer { mux.stop() }
            #expect(try await UsbmuxClient(socketPath: mux.socketPath).listDevices().isEmpty)
        }

        @Test func slowListTimesOut() async throws {
            let mux = FakeUsbmuxd()
            mux.faults.listDelay = 6
            try mux.start()
            defer { mux.stop() }
            let started = Date()
            await #expect(throws: UsbmuxError.timeout) { _ = try await UsbmuxClient(socketPath: mux.socketPath).listDevices(timeout: 0.3) }
            // The point is that it gave up before the list arrived. On a busy machine the 0.3 s timer has fired more than a
            // second late, so the bound is the list delay, with room, and not the timeout.
            #expect(Date().timeIntervalSince(started) < 5)
        }

        @Test func connectOpensARawStreamToTheMappedPort() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let mux = FakeUsbmuxd(devices: [.init(deviceID: 7, udid: fakeUDID)], portMap: [41080: origin.port])
            try mux.start()
            defer { mux.stop() }
            let client = UsbmuxClient(socketPath: mux.socketPath)
            let queue = DispatchQueue(label: "test")
            let stream = try await client.connect(deviceID: 7, port: 41080, queue: queue)
            defer { stream.cancel() }
            try await stream.sendAll(Array("hello usbmux".utf8))
            let echoed = try await stream.receiveExactly(12)
            #expect(String(decoding: echoed, as: UTF8.self) == "hello usbmux")
            #expect(mux.connectRequests == [.init(deviceID: 7, port: 41080)])
        }

        @Test func noBytesAfterTheResultAreSwallowed() async throws {
            // The origin speaks first, so its bytes are in flight the moment the result goes out.
            let count = 300_000
            let origin = try await LocalOrigin.start(.halfCloser(sendBytes: count, seed: 11))
            defer { origin.stop() }
            let mux = FakeUsbmuxd(devices: [.init(deviceID: 1, udid: fakeUDID)], portMap: [41080: origin.port])
            try mux.start()
            defer { mux.stop() }
            let stream = try await UsbmuxClient(socketPath: mux.socketPath).connect(deviceID: 1, port: 41080, queue: DispatchQueue(label: "test"))
            defer { stream.cancel() }
            var hasher = SHA256Accumulator()
            var total = 0
            while total < count, let chunk = try await stream.receiveSome(max: 64 * 1024) {
                hasher.update(chunk)
                total += chunk.count
            }
            #expect(total == count)
            #expect(hasher.hex == ByteGenerator.sha256(count: count, seed: 11))
        }

        @Test func resultCodesBecomeTypedErrors() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let mux = FakeUsbmuxd(devices: [.init(deviceID: 1, udid: fakeUDID)], portMap: [41080: origin.port])
            try mux.start()
            defer { mux.stop() }
            let client = UsbmuxClient(socketPath: mux.socketPath)
            let queue = DispatchQueue(label: "test")

            // 2: unknown device
            await #expect(throws: UsbmuxError.badDevice) { _ = try await client.connect(deviceID: 99, port: 41080, queue: queue) }
            // 3: known device, nothing mapped on that port
            await #expect(throws: UsbmuxError.connectionRefused) { _ = try await client.connect(deviceID: 1, port: 41081, queue: queue) }
            // 6 and the rest, forced
            mux.faults.connectResult = 6
            await #expect(throws: UsbmuxError.badVersion) { _ = try await client.connect(deviceID: 1, port: 41080, queue: queue) }
            mux.faults.connectResult = 1
            await #expect(throws: UsbmuxError.badCommand) { _ = try await client.connect(deviceID: 1, port: 41080, queue: queue) }
            mux.faults.connectResult = 9
            await #expect(throws: UsbmuxError.unexpectedResult(9)) { _ = try await client.connect(deviceID: 1, port: 41080, queue: queue) }
            mux.faults.connectResult = nil
            let ok = try await client.connect(deviceID: 1, port: 41080, queue: queue)
            ok.cancel()
        }

        @Test func slowConnectTimesOut() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let mux = FakeUsbmuxd(devices: [.init(deviceID: 1, udid: fakeUDID)], portMap: [41080: origin.port])
            mux.faults.connectDelay = 2
            try mux.start()
            defer { mux.stop() }
            await #expect(throws: UsbmuxError.timeout) {
                _ = try await UsbmuxClient(socketPath: mux.socketPath).connect(deviceID: 1, port: 41080, queue: DispatchQueue(label: "t"), timeout: 0.3)
            }
        }

        @Test func eventsReplayThenFollowAttachDetachPaired() async throws {
            let mux = FakeUsbmuxd(devices: [.init(deviceID: 1, udid: fakeUDID)])
            try mux.start()
            defer { mux.stop() }
            let log = EventLog(UsbmuxClient(socketPath: mux.socketPath).events())
            defer { log.stop() }

            #expect(await log.waitFor({ $0 == .listening }))
            #expect(await log.waitFor({ if case .attached(let d) = $0 { d.deviceID == 1 } else { false } }))

            mux.attach(.init(deviceID: 2, udid: otherUDID))
            #expect(await log.waitFor({ if case .attached(let d) = $0 { d.deviceID == 2 && d.serialNumber == otherUDID } else { false } }))
            mux.announcePaired(deviceID: 2)
            #expect(await log.waitFor({ $0 == .paired(deviceID: 2) }))
            mux.detach(deviceID: 2)
            #expect(await log.waitFor({ $0 == .detached(deviceID: 2) }))
        }

        @Test func eventsReconnectAfterTheSubscriptionIsCut() async throws {
            let mux = FakeUsbmuxd(devices: [.init(deviceID: 1, udid: fakeUDID)])
            try mux.start()
            defer { mux.stop() }
            let log = EventLog(UsbmuxClient(socketPath: mux.socketPath).events(maxBackoff: 0.3))
            defer { log.stop() }
            #expect(await log.waitFor({ $0 == .listening }))

            mux.dropListeners()
            #expect(await log.waitFor { if case .lost = $0 { true } else { false } })
            // It comes back and replays the attached device.
            #expect(await log.waitForListening(count: 2))
            #expect(await waitUntil { log.count { if case .attached = $0 { true } else { false } } >= 2 })
        }

        @Test func eventsSurviveTheDaemonDisappearingAndReturning() async throws {
            let path = FakeUsbmuxd.temporarySocketPath()
            let mux = FakeUsbmuxd(socketPath: path, devices: [.init(deviceID: 1, udid: fakeUDID)])
            try mux.start()
            let log = EventLog(UsbmuxClient(socketPath: path).events(maxBackoff: 0.3))
            defer { log.stop() }
            #expect(await log.waitFor({ $0 == .listening }))

            mux.stop()
            #expect(await log.waitFor { if case .lost = $0 { true } else { false } })
            // While it is gone the stream keeps trying rather than finishing.
            try await Task.sleep(for: .milliseconds(500))

            let back = FakeUsbmuxd(socketPath: path, devices: [.init(deviceID: 5, udid: otherUDID)])
            try back.start()
            defer { back.stop() }
            #expect(await log.waitForListening(count: 2))
            #expect(await log.waitFor({ if case .attached(let d) = $0 { d.deviceID == 5 } else { false } }))
        }

        @Test func cancellingTheStreamStopsTheSubscription() async throws {
            let mux = FakeUsbmuxd()
            try mux.start()
            defer { mux.stop() }
            let stream = UsbmuxClient(socketPath: mux.socketPath).events()
            let task = Task { for await _ in stream {} }
            #expect(await waitUntil { mux.counters.listeners == 1 })
            task.cancel()
            #expect(await waitUntil { mux.counters.listeners == 0 })
        }
    }
}

extension EventLog {
    func waitForListening(count n: Int) async -> Bool {
        await waitUntil { self.count { $0 == .listening } >= n }
    }
}

import CryptoKit

struct SHA256Accumulator {
    private var hasher = SHA256()
    mutating func update(_ bytes: [UInt8]) { hasher.update(data: bytes) }
    var hex: String { ByteGenerator.hex(hasher.finalize()) }
}
