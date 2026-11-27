import Foundation
import GreedProtocol
import GreedTestSupport
import Network
import Testing

@testable import GreedLink

private func readFile(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }

private func occupy(port: UInt16) throws -> NWListener {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
    let listener = try NWListener(using: parameters)
    listener.newConnectionHandler = { $0.cancel() }
    listener.start(queue: DispatchQueue(label: "occupier"))
    return listener
}

extension LinkTests {
    @Suite struct LinkForwarderTests {
        @Test func curlThroughForwarderMuxAndEngineReachesTheOrigin() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let forwarder = LinkForwarder(dialer: rig.dialer())
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }

            let out = temporaryPath("hello")
            defer { try? FileManager.default.removeItem(atPath: out) }
            let result = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello", output: out)
            #expect(result.exitCode == 0)
            #expect(readFile(out) == "hello")
            #expect(rig.mux.connectRequests.contains(.init(deviceID: 1, port: Wire.phoneProxyPort)))
            #expect(await waitUntil { forwarder.snapshot().totalSessions >= 1 && forwarder.snapshot().activeSessions == 0 })
            let snap = forwarder.snapshot()
            #expect(snap.bytesUp > 0 && snap.bytesDown >= 5)
            #expect(snap.phase == .listening && snap.port == port)
        }

        @Test func controlApiIsReachableThroughTheForwarderToo() async throws {
            // The forwarder never parses payload, so the same pipe carries control requests.
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let forwarder = LinkForwarder(dialer: rig.dialer())
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }
            let status = try await PhoneClient(dialer: .tcp(host: "127.0.0.1", port: port)).status()
            #expect(status.instanceID == rig.phone.instanceID)
        }

        @Test func largeTransferKeepsItsSHA256() async throws {
            // 16 MiB by default: 64 MiB in this process pushed the whole test run's footprint up by about 70 MB, which failed the
            // proxy's bounded-memory test when the two ran at the same time. GREED_LINK_STREAM_MIB=64 restores the long form.
            let mib = Int(ProcessInfo.processInfo.environment["GREED_LINK_STREAM_MIB"] ?? "") ?? 16
            let count = mib << 20
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let forwarder = LinkForwarder(dialer: rig.dialer())
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }

            let out = temporaryPath("big")
            defer { try? FileManager.default.removeItem(atPath: out) }
            let result = try await curlThroughSocks(
                proxyPort: port, url: "http://127.0.0.1:\(origin.port)/bytes/\(count)?seed=5", output: out, maxTime: 240
            )
            #expect(result.exitCode == 0)
            let size = (try? FileManager.default.attributesOfItem(atPath: out)[.size] as? Int) ?? 0
            #expect(size == count)
            #expect(try sha256Hex(ofFile: out) == ByteGenerator.sha256(count: count, seed: 5))
            #expect(await waitUntil { forwarder.snapshot().bytesDown >= UInt64(count) })
        }

        @Test func uploadHashesMatchAtTheOrigin() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let forwarder = LinkForwarder(dialer: rig.dialer())
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }

            let count = 8 << 20
            var generator = ByteGenerator(seed: 9)
            let payload = temporaryPath("upload")
            FileManager.default.createFile(atPath: payload, contents: generator.next(count))
            defer { try? FileManager.default.removeItem(atPath: payload) }
            let out = temporaryPath("upload-reply")
            defer { try? FileManager.default.removeItem(atPath: out) }
            let result = try await curlThroughSocks(
                proxyPort: port, url: "http://127.0.0.1:\(origin.port)/sink", output: out, extra: ["--data-binary", "@\(payload)"]
            )
            #expect(result.exitCode == 0)
            #expect(readFile(out).contains(ByteGenerator.sha256(count: count, seed: 9)))
        }

        @Test func detachMidStreamAbortsTheTransferAndFreesTheSession() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let forwarder = LinkForwarder(dialer: rig.dialer())
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }

            // 256 MiB at a capped rate lasts far longer than the detach delay.
            async let result = curlThroughSocks(
                proxyPort: port, url: "http://127.0.0.1:\(origin.port)/bytes/\(256 << 20)?seed=1",
                extra: ["--limit-rate", "20M"], maxTime: 60
            )
            #expect(await waitUntil { forwarder.snapshot().bytesDown > 1 << 20 })
            let detachedAt = Date()
            rig.mux.detach(deviceID: 1)
            let r = try await result
            #expect(r.exitCode != 0, "transfer must not report success after a detach")
            #expect(Date().timeIntervalSince(detachedAt) < 10)
            #expect(await waitUntil { forwarder.snapshot().activeSessions == 0 })
        }

        @Test func dialFailureClosesTheClientAtOnce() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            rig.mux.faults.connectResult = 3
            let forwarder = LinkForwarder(dialer: rig.dialer())
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }

            let started = Date()
            let result = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:9/never", maxTime: 20)
            #expect(result.exitCode != 0)
            #expect(Date().timeIntervalSince(started) < 5)
            #expect(await waitUntil { forwarder.snapshot().dialFailures >= 1 })
            #expect(forwarder.snapshot().activeSessions == 0)
        }

        @Test func fastRejectResetsClientsWithoutDialling() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let forwarder = LinkForwarder(dialer: rig.dialer())
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }
            forwarder.setFastReject(true)
            let before = rig.mux.counters.connects

            let result = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:9/never", maxTime: 20)
            #expect(result.exitCode != 0)
            #expect(result.seconds < 5)
            #expect(await waitUntil { forwarder.snapshot().rejectedSessions >= 1 })
            #expect(rig.mux.counters.connects == before)
            #expect(forwarder.snapshot().fastReject)

            forwarder.setFastReject(false)
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let ok = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello")
            #expect(ok.exitCode == 0)
        }

        @Test func sessionCapRejectsTheOverflow() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let forwarder = LinkForwarder(dialer: rig.dialer(), maxSessions: 2)
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }

            let holders = (0..<3).map { _ in RawTCP(port: port) }
            defer { holders.forEach { $0.close() } }
            #expect(await waitUntil { forwarder.snapshot().totalSessions == 3 })
            #expect(forwarder.snapshot().activeSessions == 2)
            #expect(forwarder.snapshot().rejectedSessions == 1)
        }

        @Test func busyPortFallsBackToTheNextOne() async throws {
            // Find a free port with room above it, occupy it, and ask the forwarder for it. The forwarder tries up to
            // fifteen ports past the one it is asked for, and a port within sixteen of 65535 leaves it nowhere to go.
            var base: UInt16 = 0
            for _ in 0..<64 where base == 0 || base >= 65_500 {
                let probe = try await StubServer(response: [])
                base = probe.port
                probe.stop()
            }
            try #require(base != 0 && base < 65_500, "no free port with room above it")
            try await Task.sleep(for: .milliseconds(100))
            let squatter = try occupy(port: base)
            defer { squatter.cancel() }
            try await Task.sleep(for: .milliseconds(200))

            let forwarder = LinkForwarder(dialer: PhoneDialer.tcp(host: "127.0.0.1", port: 1))
            let bound = try await forwarder.start(preferredPort: base)
            defer { forwarder.stop() }
            #expect(bound != base)
            // Compared as Int: sixteen added to a port number does not always fit in the port's own type.
            #expect(Int(bound) > Int(base) && Int(bound) < Int(base) + 16)
            #expect(forwarder.snapshot().port == bound)
        }

        @Test func listensOnLoopbackOnly() async throws {
            let forwarder = LinkForwarder(dialer: PhoneDialer.tcp(host: "127.0.0.1", port: 1))
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }
            let output = try await shell("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN"])
            #expect(output.contains("127.0.0.1:\(port)"), "lsof said: \(output)")
            #expect(!output.contains("*:\(port)"))
        }

        @Test func stopClosesTheListener() async throws {
            let forwarder = LinkForwarder(dialer: PhoneDialer.tcp(host: "127.0.0.1", port: 1))
            let port = try await forwarder.start(preferredPort: 0)
            forwarder.stop()
            #expect(forwarder.snapshot().phase == .idle)
            let outcome = await PhoneProbe(dialer: .tcp(host: "127.0.0.1", port: port)).probe()
            // Under load the kernel sometimes reports the closed port as "not connected" instead of "refused"; what matters
            // is that nothing answers.
            #expect(!outcome.isSuccess && outcome != .silent, "\(outcome)")
        }

        @Test func rateCountersMoveWhileTrafficFlows() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let forwarder = LinkForwarder(dialer: rig.dialer())
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }
            async let result = curlThroughSocks(
                proxyPort: port, url: "http://127.0.0.1:\(origin.port)/bytes/\(40 << 20)?seed=2", extra: ["--limit-rate", "10M"]
            )
            let sawRate = await waitUntil(timeout: 8) { forwarder.snapshot().downBytesPerSecond > 1_000_000 }
            _ = try await result
            #expect(sawRate)
        }
    }
}

/// A TCP client that connects and then just sits there.
final class RawTCP: Sendable {
    let connection: NWConnection

    init(port: UInt16) {
        connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        connection.start(queue: DispatchQueue(label: "raw-tcp"))
    }

    func close() { connection.cancel() }
}

func shell(_ path: String, _ arguments: [String]) async throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}
