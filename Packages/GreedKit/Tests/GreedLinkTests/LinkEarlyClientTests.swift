import Foundation
import GreedProtocol
import GreedTestSupport
import Network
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

        @Test func aHoldThatNeverEndsResetsTheHeldClientInsteadOfDiallingIt() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let forwarder = LinkForwarder(dialer: rig.dialer(), startUndecided: true)
            forwarder.holdLimit = 0.3
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }
            let before = rig.mux.counters.connects

            let held = RawTCP(port: port)
            defer { held.close() }
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 1 })
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 0 && forwarder.snapshot().rejectedSessions == 1 })
            #expect(!(await waitUntil(timeout: 0.5) { rig.mux.counters.connects != before }), "no decision means no dial")
            #expect(forwarder.snapshot().dialFailures == 0)
        }

        @Test func aHeldClientThatHangsUpIsDroppedAtOnceAndNeverDialled() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let forwarder = LinkForwarder(dialer: rig.dialer(), startUndecided: true)
            // Far beyond the test: only the hang-up itself may end the session.
            forwarder.holdLimit = 120
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }
            let before = rig.mux.counters.connects

            let client = RawTCP(port: port)
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 1 })
            client.close()
            // Nothing has been decided: the session must go on the hang-up alone.
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 0 })
            forwarder.setFastReject(false)
            #expect(!(await waitUntil(timeout: 0.5) { rig.mux.counters.connects != before }), "a dead client is not dialled")
            #expect(forwarder.snapshot().dialFailures == 0)
        }

        @Test func aHeldClientThatSendsItsRequestAndThenHangsUpIsDroppedAndNeverDialled() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let forwarder = LinkForwarder(dialer: rig.dialer(), startUndecided: true)
            forwarder.holdLimit = 120
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }
            let before = rig.mux.counters.connects

            let client = RawTCP(port: port)
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 1 })
            // The handshake bytes use up the first receive; the hang-up after them must still be seen.
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                client.connection.send(content: Data("CONNECT x:443 HTTP/1.1\r\n\r\n".utf8), completion: .contentProcessed { _ in done.resume() })
            }
            client.close()
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 0 })
            forwarder.setFastReject(false)
            #expect(!(await waitUntil(timeout: 0.5) { rig.mux.counters.connects != before }), "a dead client is not dialled")
        }

        @Test func bytesAHeldClientSendsAreRelayedOnceTheLinkIsDecided() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let forwarder = LinkForwarder(dialer: rig.dialer(), startUndecided: true)
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }

            // A status request through the forwarder: the HTTP request is sent while the client is held.
            async let status = PhoneClient(dialer: .tcp(host: "127.0.0.1", port: port)).status()
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 1 })
            forwarder.setFastReject(false)
            #expect(try await status.instanceID == rig.phone.instanceID)
        }

        @Test func aRestartAfterAVerdictToRejectHoldsEarlyClientsAgain() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let forwarder = LinkForwarder(dialer: rig.dialer(), startUndecided: true)
            _ = try await forwarder.start(preferredPort: 0)
            forwarder.setFastReject(true)
            #expect(forwarder.snapshot().fastReject)
            forwarder.stop()
            forwarder.holdUntilDecided()
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }
            #expect(!forwarder.snapshot().fastReject, "the old verdict is forgotten with the decision")

            let early = RawTCP(port: port)
            defer { early.close() }
            #expect(await waitUntil { forwarder.snapshot().totalSessions == 1 })
            #expect(forwarder.snapshot().activeSessions == 1, "held, not reset by the stale verdict")
            #expect(forwarder.snapshot().rejectedSessions == 0)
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
