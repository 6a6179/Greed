import Darwin
import Foundation
import GreedProtocol
import GreedTestSupport
import Testing

@testable import GreedLink

/// A raw loopback listener (no SO_REUSEADDR), held until released.
private final class PortHolder: @unchecked Sendable {
    private var fd: Int32 = -1
    nonisolated(unsafe) static var lastErrno: Int32 = 0

    /// Retries while the previous owner's listener is still going away.
    init?(port: UInt16, timeout: Double = 3) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let s = socket(AF_INET, SOCK_STREAM, 0)
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = port.bigEndian
            inet_pton(AF_INET, "127.0.0.1", &a.sin_addr)
            let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            if rc != 0 { Self.lastErrno = errno }
            if rc == 0, listen(s, 4) == 0 {
                fd = s
                return
            }
            close(s)
            usleep(5000)
        }
        return nil
    }

    func release() {
        if fd >= 0 { close(fd) }
        fd = -1
    }
}

/// A port that was free a moment ago, with room above it: the forwarder tries up to fifteen ports past the one it is
/// asked for, and a port within sixteen of 65535 leaves it nowhere to go.
private func freePort() async throws -> UInt16 {
    var port: UInt16 = 0
    for _ in 0..<64 where port == 0 || port >= 65_500 {
        let probe = try await StubServer(response: [])
        port = probe.port
        probe.stop()
    }
    try #require(port != 0 && port < 65_500, "no free port with room above it")
    try await Task.sleep(for: .milliseconds(150))
    return port
}

extension LinkTests {
    @Suite struct PostReviewTests {
        @Test func stopDuringARebindWaitLeavesNoListenerAndTheNextStartWorks() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let base = try await freePort()
            var configuration = rig.supervisorConfiguration()
            configuration.forwarderPort = base
            // Once ready the probe loop looks at the forwarder every 3 s, which leaves time to take the port first.
            configuration.healthyInterval = 3.0
            let supervisor = LinkSupervisor(configuration: configuration)
            try await supervisor.start()
            #expect(await waitUntil { await supervisor.current().forwarder.port == base })

            // The listener goes away and something else takes the port, so the rebind loop has to wait for it.
            #expect(await waitUntil { await supervisor.current().state == .ready })
            supervisor.forwarder.stop()
            let holder = try #require(PortHolder(port: base), "could not take the port: errno \(PortHolder.lastErrno) phase \(supervisor.forwarder.snapshot().phase)")
            try await Task.sleep(for: .milliseconds(3600))
            #expect(supervisor.forwarder.snapshot().phase != .listening)

            // The port frees up at the very moment the supervisor is stopped.
            holder.release()
            await supervisor.stop()
            try await Task.sleep(for: .milliseconds(1200))
            #expect(supervisor.forwarder.snapshot().phase == .idle, "a stopped supervisor must not keep a listener")
            #expect(supervisor.forwarder.snapshot().port == nil)

            // And the link is usable again.
            let again = try await supervisor.start()
            #expect(again == base)
            await supervisor.stop()
        }

        @Test func aProbeThatFinishesAfterStopDoesNotOverwriteTheResetState() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            var configuration = rig.supervisorConfiguration()
            configuration.silenceDeadline = 1.5
            configuration.probeDeadline = 5
            let supervisor = LinkSupervisor(configuration: configuration)
            rig.mux.faults.acceptThenSilent = true
            try await supervisor.start()
            // The first probe is under way and will stay silent for 1.5 s.
            try await Task.sleep(for: .milliseconds(700))
            await supervisor.stop()
            let afterStop = await supervisor.current()
            #expect(afterStop.lastProbeAt == nil)
            try await Task.sleep(for: .milliseconds(2000))
            let later = await supervisor.current()
            #expect(later.state == afterStop.state)
            #expect(later.lastProbeAt == nil, "the probe that was cut off must not record its result")
            #expect(later.lastProbeMilliseconds == nil)
        }
    }
}
