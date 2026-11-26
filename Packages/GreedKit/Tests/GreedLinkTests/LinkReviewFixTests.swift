import Foundation
import GreedProtocol
import GreedTestSupport
import Network
import Testing

@testable import GreedLink

/// Regressions for the review findings on the Mac link.
extension LinkTests {
    @Suite struct LinkReviewFixes {
        @Test func aCancelledWaitTimerDoesNotWakeTheNextWait() async throws {
            let wakeup = Wakeup()
            wakeup.signal()
            await wakeup.wait(timeout: 30)   // returns at once; its timer is cancelled
            let started = ContinuousClock.now
            await wakeup.wait(timeout: 0.6)
            let elapsed = started.duration(to: .now)
            #expect(elapsed >= .milliseconds(500), "the second wait ended after \(elapsed)")
        }

        @Test func startIsIdempotentAndStopResetsTheState() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            let first = try await supervisor.start()
            let second = try await supervisor.start()
            #expect(first == second)
            #expect(await waitUntil { await supervisor.current().state == .ready })

            await supervisor.stop()
            let stopped = await supervisor.current()
            #expect(stopped.devices.isEmpty)
            #expect(!stopped.usbmuxReachable)
            #expect(stopped.lastProbeAt == nil)

            // A device that went away while stopped must not come back from the old list.
            rig.mux.detach(deviceID: 1)
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await waitUntil { await supervisor.current().state == .noDevice })
            #expect(await supervisor.current().devices.isEmpty)
        }

        @Test func aStoredChoiceThatIsAbsentIsReportedWhileAnotherPhoneIsAttached() async throws {
            let rig = try await Rig.make()   // exactly one attached phone
            defer { Task { await rig.stop() } }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration(preferredUDID: "00000000-NOTHERE"))
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await waitUntil { await supervisor.current().devices.count == 1 })
            let snap = await supervisor.current()
            #expect(snap.chosenDeviceMissing)
            #expect(snap.selectedUDID == nil, "an absent stored phone is never swapped for another one")
            #expect(snap.state == .noDevice)

            await supervisor.selectDevice(udid: nil)
            #expect(await waitUntil { await supervisor.current().state == .ready })
            #expect(await !supervisor.current().chosenDeviceMissing)
        }

        @Test func aListenerThatFailsAfterBindingIsReportedAndRebound() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let forwarder = LinkForwarder(dialer: rig.dialer())
            _ = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }
            forwarder.deliverListenerStateForTesting(.failed(.posix(.ENETDOWN)))
            #expect(forwarder.snapshot().phase == .failed)
            forwarder.deliverListenerStateForTesting(.ready)
            #expect(forwarder.snapshot().phase == .listening)

            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await waitUntil { await supervisor.current().state == .ready })
            let before = await supervisor.current().forwarder.port
            supervisor.forwarder.deliverListenerStateForTesting(.failed(.posix(.ECONNABORTED)))
            #expect(await supervisor.current().forwarder.phase == .failed)
            #expect(await waitUntil { await supervisor.current().forwarder.phase == .listening })
            let after = await supervisor.current().forwarder.port
            #expect(before != nil && before == after, "the helper's settings point at this exact port")
        }

        @Test func theSessionCapFollowsTheDescriptorLimit() {
            #expect(LinkForwarder.affordableSessions(requested: 512, descriptorLimit: 256) == 96)
            #expect(LinkForwarder.affordableSessions(requested: 512, descriptorLimit: 4096) == 512)
            #expect(LinkForwarder.affordableSessions(requested: 512, descriptorLimit: 10) == 8)
            #expect(LinkForwarder.affordableSessions(requested: 4, descriptorLimit: 4096) == 4)
        }
    }
}
