import Foundation
import GreedProtocol
import GreedProxy
import GreedTestSupport
import Network
import Testing

extension ProxyTests {
    @Suite struct RealClients {
        @Test func socks5Ipv6Literal() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            defer { Task { await h.stop() } }

            let loopbackV6 = [UInt8](repeating: 0, count: 15) + [1]
            let c = try await socks5Tunnel(proxy: h.port, .ipv6(loopbackV6), port: origin.port)
            defer { c.close() }
            try await c.send("v6")
            #expect(String(decoding: await c.receive(exactly: 2).0, as: UTF8.self) == "v6")
        }


        @Test(arguments: [
            ["--socks5-hostname"], ["--socks5"], ["--socks4a"], ["--socks4"],
        ])
        func curlSocks(flag: [String]) async throws {
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            defer { Task { await h.stop() } }

            let r = try await runCurl(flag + ["127.0.0.1:\(h.port)", "http://127.0.0.1:\(origin.port)/hello"])
            #expect(r.status == 0, "curl \(flag): \(r.stderr)")
            #expect(String(decoding: r.stdout, as: UTF8.self) == "hello")
        }

        @Test func curlSocks5HostnameWithDomain() async throws {
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            defer { Task { await h.stop() } }

            let r = try await runCurl(["--socks5-hostname", "127.0.0.1:\(h.port)", "http://localhost:\(origin.port)/hello"])
            #expect(r.status == 0, "\(r.stderr)")
            #expect(String(decoding: r.stdout, as: UTF8.self) == "hello")
        }

        @Test func curlHttpProxyForwardAndConnect() async throws {
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            defer { Task { await h.stop() } }
            let url = "http://127.0.0.1:\(origin.port)/hello"

            let plain = try await runCurl(["-x", "http://127.0.0.1:\(h.port)", url])
            #expect(plain.status == 0, "\(plain.stderr)")
            #expect(String(decoding: plain.stdout, as: UTF8.self) == "hello")

            let tunnel = try await runCurl(["-x", "http://127.0.0.1:\(h.port)", "-p", url])
            #expect(tunnel.status == 0, "\(tunnel.stderr)")
            #expect(String(decoding: tunnel.stdout, as: UTF8.self) == "hello")
        }

        @Test func curlPostBodyThroughForwarder() async throws {
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            let h = try await makeHarness(exempt: [origin.port])
            defer { Task { await h.stop() } }

            let payload = String(repeating: "greed", count: 40_000)
            let r = try await runCurl(["-x", "http://127.0.0.1:\(h.port)", "--data-binary", payload, "http://127.0.0.1:\(origin.port)/sink"])
            #expect(r.status == 0, "\(r.stderr)")
            let expected = ByteGenerator.hex(.init(sha256Of: Data(payload.utf8)))
            #expect(String(decoding: r.stdout, as: UTF8.self) == "\(payload.utf8.count) \(expected)")
        }

        @Test func urlSessionSocksAndHttpProxy() async throws {
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }
            // CFNetwork never proxies loopback destinations, so the URL uses a made-up name that only the proxy's
            // dialer maps to loopback.
            let h = try await makeHarness(exempt: [origin.port], dialer: NetworkDialer(hostAliases: ["origin.greed-test": "localhost"]))
            defer { Task { await h.stop() } }

            let socks = URLSessionConfiguration.ephemeral
            socks.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: h.port)!))]
            socks.timeoutIntervalForRequest = 15
            let (data, response) = try await URLSession(configuration: socks).data(from: URL(string: "http://origin.greed-test:\(origin.port)/hello")!)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: data, as: UTF8.self) == "hello")
            let afterSocks = await h.snapshot().sessions.total
            #expect(afterSocks >= 1, "the request must have gone through the proxy")

            let http = URLSessionConfiguration.ephemeral
            http.connectionProxyDictionary = [
                "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": Int(h.port),
            ]
            http.timeoutIntervalForRequest = 15
            let (data2, response2) = try await URLSession(configuration: http).data(from: URL(string: "http://origin.greed-test:\(origin.port)/hello")!)
            #expect((response2 as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: data2, as: UTF8.self) == "hello")
            let afterHTTP = await h.snapshot().sessions.total
            #expect(afterHTTP > afterSocks, "the HTTP proxy request must have gone through the proxy")
        }
    }
}
