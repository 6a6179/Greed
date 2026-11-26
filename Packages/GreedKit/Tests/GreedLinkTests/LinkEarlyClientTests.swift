import Foundation
import GreedProtocol
import GreedTestSupport
import Testing

@testable import GreedLink

private func reaches(_ supervisor: LinkSupervisor, timeout: Double = 10, _ predicate: @Sendable @escaping (LinkSnapshot) -> Bool) async -> Bool {
    await waitUntil(timeout: timeout) { predicate(await supervisor.current()) }
}

extension LinkTests {
    /// A client that connects before the link is decided is held, then served or reset. It is never accepted and dropped.
    @Suite struct LinkEarlyClientTests {
        @Test func aClientThatArrivesBeforeTheDecisionIsHeldThenRelayed() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let forwarder = LinkForwarder(dialer: rig.dialer(), startUndecided: true)
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }
            let before = rig.mux.counters.connects

            async let result = curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello", maxTime: 20)
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 1 })
            #expect(rig.mux.counters.connects == before, "a held client is not dialled")
            #expect(forwarder.snapshot().dialFailures == 0)

            forwarder.setFastReject(false)
            #expect(try await result.exitCode == 0)
            #expect(rig.mux.counters.connects == before + 1)
        }

        @Test func aHeldClientIsResetWhenTheDecisionIsToReject() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let forwarder = LinkForwarder(dialer: rig.dialer(), startUndecided: true)
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }
            let before = rig.mux.counters.connects

            let held = RawTCP(port: port)
            defer { held.close() }
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 1 })
            forwarder.setFastReject(true)
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 0 })
            let snap = forwarder.snapshot()
            #expect(snap.rejectedSessions == 1 && snap.dialFailures == 0 && snap.fastReject)
            #expect(rig.mux.counters.connects == before)

            // Once decided, a new client is turned away at once and never held.
            let late = RawTCP(port: port)
            defer { late.close() }
            #expect(await waitUntil { forwarder.snapshot().rejectedSessions == 2 })
        }

        @Test func aHoldThatNeverEndsIsReleasedAfterItsLimit() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let forwarder = LinkForwarder(dialer: rig.dialer(), startUndecided: true)
            forwarder.holdLimit = 0.3
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }

            let result = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello", maxTime: 20)
            #expect(result.exitCode == 0)
            #expect(!forwarder.snapshot().fastReject)
        }

        @Test func aHeldClientThatHangsUpLeavesNoSessionBehindOnceTheLinkIsDecided() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let forwarder = LinkForwarder(dialer: rig.dialer(), startUndecided: true)
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }

            let client = RawTCP(port: port)
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 1 })
            client.close()
            forwarder.setFastReject(false)
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 0 })
        }

        @Test func heldClientsCountTowardTheSessionCap() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let forwarder = LinkForwarder(dialer: rig.dialer(), maxSessions: 2, startUndecided: true)
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }

            let clients = (0..<3).map { _ in RawTCP(port: port) }
            defer { clients.forEach { $0.close() } }
            #expect(await waitUntil { forwarder.snapshot().totalSessions == 3 })
            #expect(forwarder.snapshot().activeSessions == 2)
            #expect(forwarder.snapshot().rejectedSessions == 1)
        }

        @Test func aRequestMadeRightAfterStartIsServedOnceTheDeviceAppears() async throws {
            let rig = try await Rig.make(devices: [])
            defer { Task { await rig.stop() } }
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            let port = try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            // No route exists yet. Before the fix this connection was accepted and closed by a dial with nowhere to go.
            async let result = curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello", maxTime: 20)
            #expect(await waitUntil { await supervisor.current().forwarder.activeSessions == 1 })
            rig.mux.attach(.init(deviceID: 1, udid: fakeUDID))
            #expect(try await result.exitCode == 0)
            #expect(await supervisor.current().forwarder.dialFailures == 0)
        }

        @Test func aRequestMadeRightAfterStartIsResetWhenNoDeviceIsAttached() async throws {
            let rig = try await Rig.make(devices: [])
            defer { Task { await rig.stop() } }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            let port = try await supervisor.start()
            defer { Task { await supervisor.stop() } }

            let result = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:9/never", maxTime: 20)
            #expect(result.exitCode != 0)
            #expect(result.seconds < 8)
            #expect(rig.mux.counters.connects == 0)
            #expect(await supervisor.current().forwarder.fastReject)
        }

        @Test func aRestartHoldsEarlyClientsAgain() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            try await supervisor.start()
            #expect(await reaches(supervisor) { $0.state == .ready })
            await supervisor.stop()

            let port = try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            let result = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello", maxTime: 20)
            #expect(result.exitCode == 0)
        }
    }
}
