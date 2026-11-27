import Darwin
import Foundation
import GreedProtocol
import GreedProxy
import GreedSupport
import GreedTestSupport
import Network
import Synchronization
import Testing

extension ProxyTests {
    @Suite struct EngineLifecycle {
        @Test func rebuildKeepsThePortAndLiveSessionsAndCountsRestarts() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            defer { Task { await h.stop() } }

            let live = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            defer { live.close() }
            let before = await h.snapshot()
            await h.engine.rebuildListener(reason: "test")
            let after = await h.eventually { $0.listener.state == .ready && $0.listener.restarts == 1 }
            #expect(after.listener.restarts == 1)
            #expect(after.listener.port == before.listener.port)
            #expect(after.sessions.active == 1)

            try await live.send("still here")
            #expect(String(decoding: await live.receive(exactly: 10).0, as: UTF8.self) == "still here")
            let fresh = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            fresh.close()
        }

        @Test func stopLeavesNoSessionsAndNothingListening() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            let c = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            defer { c.close() }
            await h.stop()
            let snap = await h.snapshot()
            #expect(snap.sessions.active == 0)
            #expect(snap.listener.state == .idle)
            #expect(await c.readAll(timeout: 5).end != .timeout)
            _ = await h.eventually { _ in origin.counters.open == 0 }
            #expect(origin.counters.open == 0, "upstream connections must be closed too")
            let late = RawClient(port: h.port)
            await #expect(throws: (any Error).self) { try await late.start() }
            late.close()
        }

        @Test func engineCanBeRestartedAfterStop() async throws {
            let h = try await makeHarness()
            await h.stop()
            try await h.engine.start(ProxyConfiguration(port: 0, lab: .simulatorDefault, security: .simulatorDefault, instanceID: "again", limits: .fast))
            let snap = await h.eventually { $0.listener.state == .ready }
            #expect(snap.listener.state == .ready)
            await #expect(throws: ProxyEngineError.alreadyStarted) {
                try await h.engine.start(ProxyConfiguration(port: 0, lab: .simulatorDefault, security: .simulatorDefault, instanceID: "x"))
            }
            await h.stop()
        }

        @Test func heartbeatGapsRebuildTheListenerAndAreCounted() async throws {
            let clock = ManualHeartbeatClock()
            let engine = ProxyEngine(
                dialer: NetworkDialer(), cellular: SilentCellularSource(), nat64Source: FixedNAT64Source(answers: []),
                synthesizer: FailingSynthesizer(), provider: StandaloneControlProvider(), log: nil, heartbeatClock: clock, testing: EngineTesting()
            )
            try await engine.start(ProxyConfiguration(port: 0, lab: .simulatorDefault, security: .simulatorDefault, instanceID: "hb", limits: .fast))
            defer { Task { await engine.stop() } }
            let h = Harness(engine: engine, port: 0, provider: StandaloneControlProvider())
            _ = await h.eventually { $0.listener.state == .ready }

            clock.advance(awake: .seconds(6))      // process suspended: both clocks jumped
            var snap = await h.eventually { $0.suspensionCount == 1 }
            #expect(snap.suspensionCount == 1)
            #expect((snap.lastSuspensionGapSeconds ?? 0) >= 5.9)
            snap = await h.eventually { $0.listener.restarts == 1 && $0.listener.state == .ready }
            #expect(snap.listener.restarts == 1)

            clock.advance(deviceAsleep: .seconds(60))   // device slept: only the continuous clock jumped
            snap = await h.eventually { $0.deviceSleepCount == 1 }
            #expect(snap.deviceSleepCount == 1)
            #expect(snap.suspensionCount == 1)
        }

        @Test func supervisorRestartsAListenerThatCouldNotBind() async throws {
            // A foreign socket without SO_REUSEPORT holds the port, so the engine's bind fails until it lets go.
            let (squatter, port) = holdLoopbackPort()

            let engine = ProxyEngine(cellular: SilentCellularSource())
            try await engine.start(ProxyConfiguration(port: port, lab: .simulatorDefault, security: .simulatorDefault, instanceID: "sq", limits: .fast))
            defer { Task { await engine.stop() } }
            let h = Harness(engine: engine, port: port, provider: StandaloneControlProvider())

            let blocked = await h.eventually(timeout: 3) { $0.listener.lastError != nil }
            #expect(blocked.listener.state != .ready)
            #expect(blocked.listener.lastError != nil, "the bind failure must be surfaced, not hidden")

            close(squatter)
            let up = await h.eventually(timeout: 15) { $0.listener.state == .ready }
            #expect(up.listener.state == .ready, "last state \(up.listener.state) error \(up.listener.lastError ?? "-")")
            #expect(up.listener.port == port)
        }

        @Test func aFailedBindKeepsItsRealErrorAndIsRetriedOncePerFailureWithTheShortBackoff() async throws {
            let (squatter, port) = holdLoopbackPort()
            var squatterOpen = true
            defer { if squatterOpen { close(squatter) } }

            let engine = ProxyEngine(cellular: SilentCellularSource())
            let seen = Mutex<[ListenerStatus]>([])
            let reader = Task {
                for await event in engine.events {
                    if case .listener(let status) = event { seen.withLock { $0.append(status) } }
                }
            }
            defer { reader.cancel() }

            let started = ContinuousClock.now
            try await engine.start(ProxyConfiguration(port: port, lab: .simulatorDefault, security: .simulatorDefault, instanceID: "bo", limits: .fast))
            defer { Task { await engine.stop() } }

            // The squatter stays until three restarts have happened, so the retries are driven by the engine alone.
            var restarts = 0
            while restarts < 3, ContinuousClock.now - started < .seconds(30) {
                try await Task.sleep(for: .milliseconds(20))
                restarts = await engine.snapshot().listener.restarts
            }
            let elapsed = ContinuousClock.now - started
            #expect(restarts >= 3, "only \(restarts) restarts in 30 s")
            // The time of the third restart stands in for "one restart per failure". Delays of 0.5, 1 and 2 s put it at
            // about 3.5 s. With every failure scheduling two restarts the delays are 1, 4 and 5 s, and a dispatch timer
            // never fires before its delay, so that schedule cannot reach the third restart before about 10 s.
            #expect(elapsed < .seconds(9), "third restart after \(elapsed)")

            close(squatter)
            squatterOpen = false
            let deadline = ContinuousClock.now + .seconds(15)
            while ContinuousClock.now < deadline, await engine.snapshot().listener.state != .ready {
                try await Task.sleep(for: .milliseconds(20))
            }
            await engine.stop()
            // Stopping emits a last status in the idle state, after which the recorded list is complete.
            let sentinelDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < sentinelDeadline, !seen.withLock({ $0.contains { $0.state == .idle } }) {
                try await Task.sleep(for: .milliseconds(20))
            }

            let all = seen.withLock { $0 }
            #expect(all.contains { $0.state == .idle }, "no status after stop")
            #expect(
                all.contains { $0.state == .failed && ($0.lastError ?? "").contains("posix 48") },
                "the bind failure was never reported with its own error: \(all.compactMap(\.lastError))"
            )
            #expect(
                !all.contains { $0.lastError == "listener cancelled by the system" },
                "the engine's own cancel was reported as the system's: \(all.map { "\($0.state) \($0.lastError ?? "-")" })"
            )
        }

        @Test func appBecomingActiveProbesWithoutDisturbingAHealthyListener() async throws {
            let h = try await makeHarness()
            defer { Task { await h.stop() } }
            await h.engine.noteAppBecameActive()
            try await Task.sleep(for: .milliseconds(600))
            let snap = await h.snapshot()
            #expect(snap.listener.restarts == 0)
            #expect(snap.listener.state == .ready)
        }

        @Test func eventsReportTheListenerComingUp() async throws {
            let engine = ProxyEngine(cellular: SilentCellularSource())
            try await engine.start(ProxyConfiguration(port: 0, lab: .simulatorDefault, security: .simulatorDefault, instanceID: "ev", limits: .fast))
            defer { Task { await engine.stop() } }
            var sawReady = false
            let reader = Task {
                for await event in engine.events {
                    if case .listener(let s) = event, s.state == .ready { return true }
                }
                return false
            }
            let timeout = Task {
                try await Task.sleep(for: .seconds(5))
                reader.cancel()
            }
            sawReady = await reader.value
            timeout.cancel()
            #expect(sawReady)
        }

        @Test func updatingBindStrategyRebuildsAndNarrowingLanDropsLanSessions() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            var sec = SecurityConfig.simulatorDefault
            sec.lanAccess = .open
            let lan = PeerSwitch()
            lan.value = true
            let h = try await makeHarness(security: sec, exempt: [origin.port], peer: { lan.apply($0) })
            defer { Task { await h.stop() } }

            let c = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            defer { c.close() }
            var cfg = ProxyConfiguration(port: h.port, lab: .simulatorDefault, security: .simulatorDefault, instanceID: "test-instance", limits: .fast)
            cfg.security.lanAccess = .off
            await h.engine.update(cfg)
            #expect(await c.readAll(timeout: 5).end != .timeout, "withdrawing LAN access must drop LAN sessions")
            let snap = await h.snapshot()
            #expect(snap.security.lanAccess == .off)
        }

        @Test func outboundAndListenerParametersCarryTheRightPolicy() throws {
            // NWParameters reads an unset required interface type back as `.other`.
            let unset = NWInterface.InterfaceType.other
            // Outbound: the pin lives here and nowhere else.
            let cell = try OutboundParameters.make(egress: .cellularRequired, cellularInterface: nil, connectTimeout: 15)
            #expect(cell.requiredInterfaceType == .cellular)
            #expect(cell.preferNoProxies)
            let tcp = cell.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options
            #expect(tcp?.noDelay == true)

            let wifi = try OutboundParameters.make(egress: .wifiProhibited, cellularInterface: nil, connectTimeout: 15)
            #expect(wifi.prohibitedInterfaceTypes?.contains(.wifi) == true)
            #expect(wifi.requiredInterfaceType == unset)

            let sys = try OutboundParameters.make(egress: .systemDefault, cellularInterface: nil, connectTimeout: 15)
            #expect(sys.requiredInterfaceType == unset)
            #expect((sys.prohibitedInterfaceTypes ?? []).isEmpty)
            #expect(sys.preferNoProxies)

            #expect(throws: OutboundParametersError.cellularInterfaceUnavailable) {
                try OutboundParameters.make(egress: .cellularInterface, cellularInterface: nil, connectTimeout: 15)
            }

            // Listener: cellular may be prohibited but is never required, and reuse follows the flag.
            let wild = ListenerParameters.make(bind: .wildcardNoCellular, allowLocalEndpointReuse: true)
            #expect(wild.prohibitedInterfaceTypes == [.cellular])
            #expect(wild.requiredInterfaceType == unset)
            #expect(wild.allowLocalEndpointReuse)
            let open = ListenerParameters.make(bind: .wildcard, allowLocalEndpointReuse: false)
            #expect((open.prohibitedInterfaceTypes ?? []).isEmpty)
            #expect(open.requiredInterfaceType == unset)
            #expect(!open.allowLocalEndpointReuse)
            let loop = ListenerParameters.make(bind: .loopbackOnly, allowLocalEndpointReuse: true)
            #expect(loop.requiredInterfaceType == .loopback)
            for b in BindStrategy.allCases {
                #expect(ListenerParameters.make(bind: b, allowLocalEndpointReuse: true).requiredInterfaceType != .cellular)
            }
        }
    }
}

/// Binds a listening socket on a loopback port the system chooses, without SO_REUSEPORT, and returns it with the port.
/// Another listener cannot bind that port until the descriptor is closed.
private func holdLoopbackPort() -> (descriptor: Int32, port: UInt16) {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
    _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    listen(descriptor, 4)
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &len) } }
    return (descriptor, UInt16(bigEndian: addr.sin_port))
}
