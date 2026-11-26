import CryptoKit
import Foundation
import GreedProtocol
import GreedProxy
import GreedTestSupport
import Network
import Synchronization
import Testing

extension ProxyTests {
    @Suite struct Relaying {
        @Test func originHalfCloseReachesClientAsFINAndClientCanStillSend() async throws {
            let origin = try await LocalOrigin.start(.halfCloser(sendBytes: 100_000, seed: 7))
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            defer { Task { await h.stop() } }

            let c = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            defer { c.close() }
            let (data, end) = await c.readAll()
            #expect(end == .eof, "an origin FIN must arrive as an orderly end, got \(end)")
            #expect(data.count == 100_000)
            // The reverse direction is still open: bytes written after the FIN reach the origin, then our own FIN does.
            try await c.send(Data(repeating: 0x42, count: 5000))
            await c.sendFIN()
            _ = await h.eventually { _ in origin.counters.clientFINs == 1 }
            #expect(origin.counters.receivedAfterOwnFIN == 5000)
            #expect(origin.counters.clientFINs == 1)
            let snap = await h.eventually { $0.sessions.active == 0 }
            #expect(snap.sessions.active == 0)
        }

        @Test func clientHalfCloseReachesOriginAndReplyStillFlows() async throws {
            let origin = try await LocalOrigin.start(.replyAfterClientFIN(reply: Array("goodbye".utf8)))
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            defer { Task { await h.stop() } }

            let c = try await socks5Tunnel(proxy: h.port, .domain("localhost"), port: origin.port)
            defer { c.close() }
            try await c.send("request")
            await c.sendFIN()
            let (data, end) = await c.readAll()
            #expect(String(decoding: data, as: UTF8.self) == "goodbye")
            #expect(end == .eof)
            #expect(origin.counters.clientFINs == 1)
            #expect(origin.counters.bytesReceived == 7)
        }

        @Test func upstreamResetIsNotPresentedAsACleanEnd() async throws {
            let origin = try await LocalOrigin.start(.resetter(readBytes: 4, sendBytes: 1000, seed: 3))
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            defer { Task { await h.stop() } }

            let c = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            defer { c.close() }
            try await c.send("ping")
            let (data, end) = await c.readAll(timeout: 5)
            #expect(data.count <= 1000)
            #expect(end != .timeout, "the session must end, not hang")
            if end == .eof {
                // Documented limit: Network.framework's forceCancel may surface as FIN; the session still ends.
                Issue.record("client saw FIN after upstream RST (forceCancel does not always send RST)")
            }
            let snap = await h.eventually { $0.sessions.active == 0 }
            #expect(snap.sessions.active == 0)
        }

        @Test func idleSessionsAreReaped() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            var limits = ProxyLimits.fast
            limits.idleTimeout = 0.4
            let h = try await makeHarness(limits: limits, exempt: [origin.port])
            defer { Task { await h.stop() } }

            let c = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            defer { c.close() }
            let (_, end) = await c.readAll(timeout: 5)
            #expect(end != .timeout)
            let snap = await h.eventually { $0.sessions.active == 0 }
            #expect(snap.sessions.active == 0)
        }

        @Test func slowReaderStallsTheSenderInsteadOfGrowingMemory() async throws {
            let origin = try await LocalOrigin.start(.slowReader(holdSeconds: 30, bytesPerSecond: 50_000))
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            defer { Task { await h.stop() } }

            let c = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            defer { c.close() }

            let before = physicalFootprint()
            let sent = SentCounter()
            let sender = Task {
                var gen = ByteGenerator(seed: 9)
                for _ in 0..<512 {            // 128 MiB offered
                    let chunk = gen.next(256 * 1024)
                    do { try await c.send(chunk) } catch { return }
                    sent.add(chunk.count)
                }
            }
            try await Task.sleep(for: .seconds(2))
            let snap = await h.snapshot()
            let growth = physicalFootprint() - before
            sender.cancel()

            // The origin reads nothing, so only kernel buffers and one chunk per hop can absorb data. The cap here is
            // generous for socket buffers; unbounded buffering of the 128 MiB offered would blow straight through it.
            #expect(snap.bytesUp < 24 << 20, "relay accepted \(snap.bytesUp) bytes from a client whose peer reads nothing")
            #expect(sent.value < 48 << 20, "client managed to send \(sent.value) bytes into a stalled path")
            #expect(growth < 48 << 20, "footprint grew by \(growth) bytes")
            #expect(origin.counters.bytesReceived < 1 << 20)
        }

        @Test func relayKeepsOneChunkInFlightPerDirection() async throws {
            let pairs = try await SocketPairs.make()
            defer { pairs.close() }
            let chunk = 32 * 1024
            let relay = pairs.makeRelay(chunk: chunk)
            pairs.queue.sync { relay.start() }

            // Left test client floods; the right test end reads nothing for a while.
            let sender = Task {
                var gen = ByteGenerator(seed: 5)
                for _ in 0..<400 {
                    do { try await pairs.leftClient.send(gen.next(64 * 1024)) } catch { return }
                }
            }
            try await Task.sleep(for: .seconds(1.5))
            let peak = pairs.queue.sync { relay.peakInFlightBytes }
            let moved = pairs.queue.sync { relay.bytesToUpstream }
            #expect(peak <= chunk, "peak in flight \(peak) exceeds one chunk")
            #expect(moved < 16 << 20)
            sender.cancel()
            pairs.queue.sync { relay.forceCancel() }
        }

        @Test func relayPropagatesFINBothWaysAndFinishesCleanly() async throws {
            let pairs = try await SocketPairs.make()
            defer { pairs.close() }
            let outcome = OutcomeBox()
            let relay = pairs.makeRelay(chunk: 4096) { outcome.set($0) }
            pairs.queue.sync { relay.start(initialToUpstream: Array("hi".utf8), initialToClient: Array("yo".utf8)) }

            #expect(String(decoding: await pairs.rightOrigin.receive(exactly: 2).0, as: UTF8.self) == "hi")
            #expect(String(decoding: await pairs.leftClient.receive(exactly: 2).0, as: UTF8.self) == "yo")
            await pairs.leftClient.sendFIN()
            #expect(await pairs.rightOrigin.receive() == .eof)
            await pairs.rightOrigin.sendFIN()
            #expect(await pairs.leftClient.receive() == .eof)
            for _ in 0..<100 where outcome.value == nil { try await Task.sleep(for: .milliseconds(20)) }
            #expect(outcome.value == .clean)
            #expect(pairs.queue.sync { relay.bytesToUpstream } == 2)
            #expect(pairs.queue.sync { relay.bytesToClient } == 2)
        }

        @Test func streamsLargeTransfersBothWaysWithMatchingSHA256() async throws {
            let mib = Int(ProcessInfo.processInfo.environment["GREED_TEST_STREAM_MIB"] ?? "") ?? 256
            let total = mib << 20
            let download = try await LocalOrigin.start(.http)
            let upload = try await LocalOrigin.start(.sink)
            defer { download.stop(); upload.stop() }
            let h = try await makeHarness(exempt: [download.port, upload.port])
            defer { Task { await h.stop() } }

            // Download: the origin generates, the client hashes what arrives.
            let d = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: download.port)
            defer { d.close() }
            try await d.send("GET /bytes/\(total)?seed=11 HTTP/1.0\r\nHost: x\r\n\r\n")
            var hasher = SHA256()
            var headBuffer = Data()
            var bodyBytes = 0
            var sawHead = false
            readLoop: while true {
                switch await d.receive(timeout: 30) {
                case .data(var data):
                    if !sawHead {
                        headBuffer.append(data)
                        guard let r = headBuffer.range(of: Data("\r\n\r\n".utf8)) else { continue }
                        sawHead = true
                        data = Data(headBuffer[r.upperBound...])
                    }
                    hasher.update(data: data)
                    bodyBytes += data.count
                case .eof: break readLoop
                case let other:
                    Issue.record("download ended with \(other) after \(bodyBytes) bytes")
                    break readLoop
                }
            }
            #expect(bodyBytes == total)
            #expect(ByteGenerator.hex(hasher.finalize()) == ByteGenerator.sha256(count: total, seed: 11))

            // Upload: the client generates and the sink origin hashes.
            let u = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: upload.port)
            defer { u.close() }
            var gen = ByteGenerator(seed: 12)
            var remaining = total
            while remaining > 0 {
                let n = min(512 * 1024, remaining)
                try await u.send(gen.next(n))
                remaining -= n
            }
            await u.sendFIN()
            let (reply, end) = await u.readAll(timeout: 30)
            #expect(end == .eof)
            #expect(String(decoding: reply, as: UTF8.self) == "\(total) \(ByteGenerator.sha256(count: total, seed: 12))\n")

            let snap = await h.eventually { $0.sessions.active == 0 }
            #expect(snap.bytesUp >= UInt64(total))
            #expect(snap.bytesDown >= UInt64(total))
        }

        @Test func fiveHundredConcurrentSessions() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            var limits = ProxyLimits.fast
            limits.sessionCap = 700
            let h = try await makeHarness(limits: limits, exempt: [origin.port])
            defer { Task { await h.stop() } }

            let target = 520
            var clients: [RawClient] = []
            // Open in waves: 128 connections may be mid-handshake at once, and a wave this size stays under it.
            for wave in 0..<(target / 40 + 1) {
                let count = min(40, target - wave * 40)
                guard count > 0 else { break }
                let made = try await withThrowingTaskGroup(of: RawClient.self) { group in
                    for _ in 0..<count {
                        group.addTask { try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port) }
                    }
                    var out: [RawClient] = []
                    for try await c in group { out.append(c) }
                    return out
                }
                clients += made
            }
            #expect(clients.count == target)
            let snap = await h.snapshot()
            #expect(snap.sessions.active == target)

            let ok = await withTaskGroup(of: Bool.self) { group in
                for (i, c) in clients.enumerated() {
                    group.addTask {
                        let msg = "session-\(i)"
                        guard (try? await c.send(msg)) != nil else { return false }
                        let (echo, end) = await c.receive(exactly: msg.utf8.count)
                        return end == nil && String(decoding: echo, as: UTF8.self) == msg
                    }
                }
                var good = 0
                for await r in group where r { good += 1 }
                return good
            }
            #expect(ok == target)
            for c in clients { c.close() }
            let done = await h.eventually(timeout: 20) { $0.sessions.active == 0 }
            #expect(done.sessions.active == 0)
            #expect(done.sessions.total >= UInt64(target))
        }
    }
}

final class SentCounter: Sendable {
    private let n = Mutex(0)
    func add(_ k: Int) { n.withLock { $0 += k } }
    var value: Int { n.withLock { $0 } }
}

final class OutcomeBox: Sendable {
    private let o = Mutex<Relay.Outcome?>(nil)
    func set(_ v: Relay.Outcome) { o.withLock { $0 = v } }
    var value: Relay.Outcome? { o.withLock { $0 } }
}

/// Two connected socket pairs on loopback for exercising `Relay` without the engine:
/// `leftClient <-> relayClient` and `relayUpstream <-> rightOrigin`.
struct SocketPairs {
    let queue: DispatchQueue
    let leftClient: RawClient
    let rightOrigin: RawClient
    let relayClient: NWConnection
    let relayUpstream: NWConnection
    let listeners: [NWListener]

    static func make() async throws -> SocketPairs {
        let queue = DispatchQueue(label: "app.greed.test-relay")
        let (leftClient, relayClient, l1) = try await pair(queue)
        let (rightOrigin, relayUpstream, l2) = try await pair(queue)
        return SocketPairs(leftClient: leftClient, rightOrigin: rightOrigin, relayClient: relayClient, relayUpstream: relayUpstream, listeners: [l1, l2], queue: queue)
    }

    private init(leftClient: RawClient, rightOrigin: RawClient, relayClient: NWConnection, relayUpstream: NWConnection, listeners: [NWListener], queue: DispatchQueue) {
        self.leftClient = leftClient
        self.rightOrigin = rightOrigin
        self.relayClient = relayClient
        self.relayUpstream = relayUpstream
        self.listeners = listeners
        self.queue = queue
    }

    /// Returns a client end and the server-side connection accepted for it, the latter started on `queue`.
    private static func pair(_ queue: DispatchQueue) async throws -> (RawClient, NWConnection, NWListener) {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        let listener = try NWListener(using: params)
        let accepted = AcceptBox()
        listener.newConnectionHandler = { c in
            c.start(queue: queue)
            accepted.set(c)
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = ProbeOnce()
            listener.stateUpdateHandler = { state in
                if case .ready = state, once.take() { continuation.resume(returning: listener.port!.rawValue) }
                if case .failed(let e) = state, once.take() { continuation.resume(throwing: e) }
            }
            listener.start(queue: queue)
        }
        let client = try await RawClient.connect(port: port)
        for _ in 0..<200 where accepted.value == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard let server = accepted.value else { throw TestFailure("no accept") }
        return (client, server, listener)
    }

    func makeRelay(chunk: Int, onFinish: @escaping @Sendable (Relay.Outcome) -> Void = { _ in }) -> Relay {
        Relay(client: relayClient, upstream: relayUpstream, queue: queue, chunk: chunk, onFinish: onFinish)
    }

    func close() {
        leftClient.close()
        rightOrigin.close()
        relayClient.forceCancel()
        relayUpstream.forceCancel()
        listeners.forEach { $0.cancel() }
    }
}

final class AcceptBox: Sendable {
    private let c = Mutex<NWConnection?>(nil)
    func set(_ v: NWConnection) { c.withLock { $0 = v } }
    var value: NWConnection? { c.withLock { $0 } }
}
