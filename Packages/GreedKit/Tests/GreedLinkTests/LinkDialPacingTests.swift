import Foundation
import GreedProtocol
import GreedTestSupport
import Network
import Synchronization
import Testing

@testable import GreedLink

/// Holds every dial that reaches it until `open()`, so the number in flight can be observed instead of timed.
private final class DialGate: Sendable {
    private struct State {
        var isOpen = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        var started = 0
        var inFlight = 0
        var peak = 0
    }

    private let state = Mutex(State())
    private let failing: Bool

    init(failing: Bool = false) { self.failing = failing }

    var started: Int { state.withLock { $0.started } }
    var peak: Int { state.withLock { $0.peak } }

    func open() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.isOpen = true
            defer { s.waiters = [] }
            return s.waiters
        }
        waiters.forEach { $0.resume() }
    }

    private func enter() {
        state.withLock { s in
            s.started += 1
            s.inFlight += 1
            s.peak = max(s.peak, s.inFlight)
        }
    }

    private func leave() { state.withLock { $0.inFlight -= 1 } }

    private func passed() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { s -> Bool in
                if s.isOpen { return true }
                s.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    /// Wraps `inner`: a dial is in flight from the moment it starts until the inner dial has returned or thrown.
    func dialer(wrapping inner: PhoneDialer) -> PhoneDialer {
        PhoneDialer(label: "gated") { queue in
            self.enter()
            defer { self.leave() }
            await self.passed()
            if self.failing { throw UsbmuxError.badDevice }
            return try await inner.dial(queue)
        }
    }
}

extension LinkTests {
    /// A burst of clients is dialled a few at a time, never all at once, and every client is still served.
    @Suite struct LinkDialPacingTests {
        @Test func aBurstNeverHasMoreDialsInFlightThanTheLimitAndEveryClientIsServed() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let gate = DialGate()
            let forwarder = LinkForwarder(dialer: gate.dialer(wrapping: rig.dialer()))
            forwarder.dialLimit = 4
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }
            let instanceID = rig.phone.instanceID

            let burst = Task {
                try await withThrowingTaskGroup(of: String.self) { group in
                    for _ in 0..<12 {
                        group.addTask { try await PhoneClient(dialer: .tcp(host: "127.0.0.1", port: port), deadline: 30).status().instanceID }
                    }
                    return try await group.reduce(into: []) { $0.append($1) }
                }
            }
            #expect(await waitUntil { gate.started == 4 })
            #expect(await waitUntil { forwarder.snapshot().totalSessions == 12 })
            #expect(!(await waitUntil(timeout: 0.5) { gate.started > 4 }), "the rest wait for a slot")
            #expect(forwarder.snapshot().activeSessions == 12, "waiting clients count toward the session cap")

            gate.open()
            let served = try await burst.value
            #expect(served.count == 12 && served.allSatisfy { $0 == instanceID })
            #expect(gate.started == 12)
            #expect(gate.peak <= 4)
            #expect(forwarder.snapshot().rejectedSessions == 0 && forwarder.snapshot().dialFailures == 0)
        }

        @Test func aSingleClientBelowTheLimitIsDialledWithoutWaiting() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let gate = DialGate()
            let forwarder = LinkForwarder(dialer: gate.dialer(wrapping: rig.dialer()))
            forwarder.dialLimit = 2
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }

            let first = RawTCP(port: port)
            let second = RawTCP(port: port)
            defer { [first, second].forEach { $0.close() } }
            // The gate is still shut, so both dials are in flight and neither had to wait for a slot.
            #expect(await waitUntil { gate.started == 2 })
            gate.open()
        }

        @Test func aWaitingClientThatHangsUpIsNeverDialled() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let gate = DialGate()
            let forwarder = LinkForwarder(dialer: gate.dialer(wrapping: rig.dialer()))
            forwarder.dialLimit = 1
            forwarder.dialWaitLimit = 120
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }

            let first = RawTCP(port: port)
            defer { first.close() }
            #expect(await waitUntil { gate.started == 1 })
            let waiter = RawTCP(port: port)
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 2 })
            waiter.close()
            // Only the hang-up may end it: the wait bound is far beyond the test.
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 1 })

            gate.open()
            #expect(!(await waitUntil(timeout: 0.5) { gate.started > 1 }), "a dead client is not dialled")
            #expect(forwarder.snapshot().rejectedSessions == 0)
        }

        @Test func aClientThatWaitsTooLongIsResetAndCountedAsRejected() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let gate = DialGate()
            let forwarder = LinkForwarder(dialer: gate.dialer(wrapping: rig.dialer()))
            forwarder.dialLimit = 1
            forwarder.dialWaitLimit = 0.3
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }

            let first = RawTCP(port: port)
            defer { first.close() }
            #expect(await waitUntil { gate.started == 1 })
            let waiter = RawTCP(port: port)
            defer { waiter.close() }
            #expect(await waitUntil { forwarder.snapshot().rejectedSessions == 1 })
            #expect(forwarder.snapshot().activeSessions == 1, "the dial in flight is not the one that was reset")

            gate.open()
            #expect(!(await waitUntil(timeout: 0.5) { gate.started > 1 }), "a reset client is not dialled")
            #expect(forwarder.snapshot().dialFailures == 0)
        }

        @Test func aFailedDialFreesItsSlotForTheNextClient() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let gate = DialGate(failing: true)
            let forwarder = LinkForwarder(dialer: gate.dialer(wrapping: rig.dialer()))
            forwarder.dialLimit = 1
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }

            let clients = (0..<3).map { _ in RawTCP(port: port) }
            defer { clients.forEach { $0.close() } }
            #expect(await waitUntil { gate.started == 1 })
            gate.open()
            #expect(await waitUntil { gate.started == 3 && forwarder.snapshot().dialFailures == 3 })
            #expect(gate.peak == 1)
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 0 })
        }

        @Test func aVerdictToRejectResetsTheClientsStillWaiting() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let gate = DialGate()
            let forwarder = LinkForwarder(dialer: gate.dialer(wrapping: rig.dialer()))
            forwarder.dialLimit = 1
            forwarder.dialWaitLimit = 120
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }

            let first = RawTCP(port: port)
            defer { first.close() }
            #expect(await waitUntil { gate.started == 1 })
            let waiters = (0..<3).map { _ in RawTCP(port: port) }
            defer { waiters.forEach { $0.close() } }
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 4 })

            forwarder.setFastReject(true)
            #expect(await waitUntil { forwarder.snapshot().rejectedSessions == 3 })
            #expect(forwarder.snapshot().activeSessions == 1)
            gate.open()
            #expect(!(await waitUntil(timeout: 0.5) { gate.started > 1 }))
        }

        @Test func clientsHeldAtStartupArePacedWhenTheDecisionReleasesThem() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let gate = DialGate()
            let forwarder = LinkForwarder(dialer: gate.dialer(wrapping: rig.dialer()), startUndecided: true)
            forwarder.dialLimit = 2
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }

            let clients = (0..<5).map { _ in RawTCP(port: port) }
            defer { clients.forEach { $0.close() } }
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 5 })
            #expect(gate.started == 0, "held, not dialled")

            forwarder.setFastReject(false)
            #expect(await waitUntil { gate.started == 2 })
            #expect(!(await waitUntil(timeout: 0.5) { gate.started > 2 }))
            gate.open()
            #expect(await waitUntil { gate.started == 5 })
            #expect(gate.peak <= 2)
        }
    }
}
