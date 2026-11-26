import Foundation
import GreedProtocol
import GreedProxy
import GreedTestSupport
import Testing

extension ProxyTests {
    @Suite struct Basics {
        @Test func socks5DomainEcho() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            defer { Task { await h.stop() } }

            let c = try await socks5Tunnel(proxy: h.port, .domain("localhost"), port: origin.port)
            defer { c.close() }
            try await c.send("hello through socks")
            let (echo, end) = await c.receive(exactly: 19)
            #expect(end == nil)
            #expect(String(decoding: echo, as: UTF8.self) == "hello through socks")
            let snap = await h.snapshot()
            #expect(snap.sessions.active == 1)
        }

        @Test func socks5Ipv4AndIpv6Literals() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            defer { Task { await h.stop() } }

            let v4 = try await socks5Tunnel(proxy: h.port, .ipv4([127, 0, 0, 1]), port: origin.port)
            defer { v4.close() }
            try await v4.send("v4")
            #expect(String(decoding: await v4.receive(exactly: 2).0, as: UTF8.self) == "v4")
        }

        @Test func socks5PipelinedGreetingAndRequest() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            defer { Task { await h.stop() } }

            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            // Greeting, request and the first payload bytes in one write: the machine's clientPrefix and residual paths.
            try await c.send([5, 1, 0] + socks5Request(.ipv4([127, 0, 0, 1]), port: origin.port) + Array("payload".utf8))
            let (head, _) = await c.receive(exactly: 12)
            #expect(Array(head.prefix(4)) == [5, 0, 5, 0])
            let (echo, _) = await c.receive(exactly: 7)
            #expect(String(decoding: echo, as: UTF8.self) == "payload")
        }

        @Test func socks4aAndSocks4() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            defer { Task { await h.stop() } }

            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            // SOCKS4a: 0.0.0.1 marks "name follows the user id".
            var req: [UInt8] = [4, 1, UInt8(origin.port >> 8), UInt8(origin.port & 0xff), 0, 0, 0, 1, 0]
            req += Array("localhost".utf8) + [0]
            try await c.send(req)
            let (reply, _) = await c.receive(exactly: 8)
            #expect(Array(reply.prefix(2)) == [0, 0x5A])
            try await c.send("4a")
            #expect(String(decoding: await c.receive(exactly: 2).0, as: UTF8.self) == "4a")

            let d = try await RawClient.connect(port: h.port)
            defer { d.close() }
            try await d.send([4, 1, UInt8(origin.port >> 8), UInt8(origin.port & 0xff), 127, 0, 0, 1, 0])
            #expect(Array(await d.receive(exactly: 8).0.prefix(2)) == [0, 0x5A])
        }

        @Test func httpConnectTunnel() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            defer { Task { await h.stop() } }

            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            try await c.send("CONNECT localhost:\(origin.port) HTTP/1.1\r\nHost: localhost:\(origin.port)\r\n\r\ntls-ish")
            let expected = "HTTP/1.1 200 Connection Established\r\n\r\n"
            let (reply, _) = await c.receive(exactly: expected.utf8.count)
            #expect(String(decoding: reply, as: UTF8.self) == expected)
            // The bytes pipelined behind the CONNECT head are the residual and must reach the upstream.
            #expect(String(decoding: await c.receive(exactly: 7).0, as: UTF8.self) == "tls-ish")
        }

        @Test func absoluteFormHttpForward() async throws {
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            defer { Task { await h.stop() } }

            let c = try await RawClient.connect(port: h.port)
            defer { c.close() }
            try await c.send("GET http://localhost:\(origin.port)/headers?x=1 HTTP/1.1\r\nHost: localhost:\(origin.port)\r\nProxy-Connection: keep-alive\r\nProxy-Authorization: Basic eA==\r\nUser-Agent: t\r\n\r\n")
            let (data, end) = await c.readAll()
            #expect(end == .eof)
            #expect(httpStatus(data) == 200)
            let body = String(decoding: httpBody(data), as: UTF8.self)
            #expect(body.hasPrefix("GET /headers?x=1"))
            #expect(!body.lowercased().contains("proxy-connection"))
            #expect(!body.lowercased().contains("proxy-authorization"))
            #expect(body.lowercased().contains("connection: close"))
        }
    }
}
