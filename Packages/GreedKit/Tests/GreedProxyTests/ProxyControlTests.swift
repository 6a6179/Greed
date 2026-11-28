import Foundation
import GreedProtocol
import GreedProxy
import GreedSupport
import Synchronization
import Testing

extension ProxyTests {
    @Suite struct ControlAPI {
        private func get(_ h: Harness, _ path: String, headers: [String] = [], host: String = "127.0.0.1", control: Bool = true) async throws -> (status: Int?, head: String, body: Data) {
            let data = try await roundTrip(port: h.port, controlRequest("GET", path, extraHeaders: headers, host: host, control: control))
            let text = String(decoding: data, as: UTF8.self)
            return (httpStatus(data), String(text.prefix(while: { $0 != "\r" || !text.contains("\r\n\r\n") })), httpBody(data))
        }

        private func fullResponse(_ h: Harness, _ request: String) async throws -> (Int?, String, Data) {
            let data = try await roundTrip(port: h.port, request)
            let headEnd = data.range(of: Data("\r\n\r\n".utf8))?.lowerBound ?? data.endIndex
            return (httpStatus(data), String(decoding: data[..<headEnd], as: UTF8.self), httpBody(data))
        }

        @Test func pingAndStatusAreServedAndWellFormed() async throws {
            let h = try await makeHarness()
            defer { Task { await h.stop() } }

            let (pingStatus, pingHead, pingBody) = try await fullResponse(h, controlRequest("GET", "/greed/v1/ping"))
            #expect(pingStatus == 200)
            #expect(pingHead.contains("Content-Type: application/json"))
            #expect(pingHead.contains("Cache-Control: no-store"))
            #expect(pingHead.contains("Connection: close"))
            #expect(!pingHead.lowercased().contains("access-control"), "CORS headers must never be sent")
            let ping = try GreedJSON.decode(PingResponse.self, from: pingBody)
            #expect(ping.ok && ping.apiVersion == Wire.apiVersion && ping.uptimeNanos > 0)

            let (status, _, body) = try await fullResponse(h, controlRequest("GET", "/greed/v1/status"))
            #expect(status == 200)
            let s = try GreedJSON.decode(StatusResponse.self, from: body)
            #expect(s.apiVersion == 1)
            #expect(s.instanceID == "test-instance")
            #expect(s.listener.state == .ready)
            #expect(s.listener.port == h.port)
            #expect(s.listener.bindStrategy == .loopbackOnly)
            #expect(s.egressPolicy == .systemDefault)
            #expect(s.labMode == false)
            #expect(s.lanAccess == .off)
            #expect(s.sessions.active >= 1)
            let raw = String(decoding: body, as: UTF8.self)
            #expect(raw.contains("\"signingExpiry\":null"))
            #expect(raw.contains("\"lastSuspensionGapSeconds\":null"))
        }

        @Test(arguments: [
            ("missing control header", "GET /greed/v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"),
            ("wrong control value", "GET /greed/v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Greed: 2\r\n\r\n"),
            ("foreign host", "GET /greed/v1/ping HTTP/1.1\r\nHost: attacker.example\r\nX-Greed: 1\r\n\r\n"),
            ("foreign host with allowed prefix", "GET /greed/v1/ping HTTP/1.1\r\nHost: 127.0.0.1.attacker.example\r\nX-Greed: 1\r\n\r\n"),
            ("origin present", "GET /greed/v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Greed: 1\r\nOrigin: http://evil.example\r\n\r\n"),
            ("fetch metadata present", "GET /greed/v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Greed: 1\r\nSec-Fetch-Site: cross-site\r\n\r\n"),
            ("duplicate host", "GET /greed/v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nHost: localhost\r\nX-Greed: 1\r\n\r\n"),
        ])
        func forbiddenControlRequestsGet403(name: String, request: String) async throws {
            let h = try await makeHarness()
            defer { Task { await h.stop() } }
            let (status, head, _) = try await fullResponse(h, request)
            #expect(status == 403, "\(name)")
            #expect(!head.lowercased().contains("access-control"))
        }

        @Test(arguments: ["127.0.0.1", "127.0.0.1:41080", "localhost", "LOCALHOST:9", "[::1]", "[::1]:41080"])
        func allowedHostsAreAccepted(host: String) async throws {
            let h = try await makeHarness()
            defer { Task { await h.stop() } }
            let (status, _, _) = try await fullResponse(h, controlRequest("GET", "/greed/v1/ping", host: host))
            #expect(status == 200, "\(host)")
        }

        @Test func routingErrors() async throws {
            let h = try await makeHarness()
            defer { Task { await h.stop() } }
            let (s404, _, _) = try await fullResponse(h, controlRequest("GET", "/greed/v1/nope"))
            #expect(s404 == 404)
            let (s405, head405, _) = try await fullResponse(h, controlRequest("POST", "/greed/v1/ping"))
            #expect(s405 == 405)
            #expect(head405.contains("Allow: GET"))
            let (sOther, _, _) = try await fullResponse(h, controlRequest("GET", "/other"))
            #expect(sOther == 404 || sOther == 400)
        }

        @Test func configPutIsGatedByLabMode() async throws {
            let h = try await makeHarness(labMode: false)
            defer { Task { await h.stop() } }
            var lab = LabConfig.simulatorDefault
            lab.ipv4LiteralStrategy = .pref64
            let body = String(decoding: try GreedJSON.encode(lab), as: UTF8.self)

            let (off, _, _) = try await fullResponse(h, controlRequest("PUT", "/greed/v1/config", body: body))
            #expect(off == 403)
            #expect(await h.snapshot().lab == .simulatorDefault)

            h.provider.setLabMode(true)
            let (on, _, respBody) = try await fullResponse(h, controlRequest("PUT", "/greed/v1/config", body: body))
            #expect(on == 200)
            #expect(try GreedJSON.decode(ConfigResponse.self, from: respBody).lab == lab)
            #expect(await h.snapshot().lab == lab)
            #expect(h.provider.appliedLabConfigs == [lab])

            // GET reflects it.
            let (_, _, cfg) = try await fullResponse(h, controlRequest("GET", "/greed/v1/config"))
            let decoded = try GreedJSON.decode(ConfigResponse.self, from: cfg)
            #expect(decoded.labMode && decoded.lab == lab && decoded.security == .simulatorDefault)
        }

        @Test func configPutValidatesTheBodyAndNeverTouchesSecurity() async throws {
            let h = try await makeHarness(labMode: true)
            defer { Task { await h.stop() } }

            // Partial LabConfig, garbage, empty object and a SecurityConfig-shaped body are all 400.
            for body in [#"{"egressPolicy":"cellularRequired"}"#, "not json", "{}", #"{"bindStrategy":"wildcard","lanAccess":"open","targetGuardEnabled":false}"#] {
                let (status, _, _) = try await fullResponse(h, controlRequest("PUT", "/greed/v1/config", body: body))
                #expect(status == 400, "\(body)")
            }

            // A full LabConfig that smuggles security keys changes the lab part only.
            let labJSON = String(decoding: try GreedJSON.encode(LabConfig.simulatorDefault), as: UTF8.self)
            let smuggled = String(labJSON.dropLast()) + #","bindStrategy":"wildcard","lanAccess":"open","targetGuardEnabled":false,"security":{"lanAccess":"open"}}"#
            let (status, _, _) = try await fullResponse(h, controlRequest("PUT", "/greed/v1/config", body: smuggled))
            #expect(status == 200)
            let snap = await h.snapshot()
            #expect(snap.security == .simulatorDefault)
            #expect(snap.listener.bindStrategy == .loopbackOnly)

            // Oversized body: the machine refuses before the handler runs.
            let big = String(repeating: " ", count: Wire.Limits.controlBodyCap + 10)
            let (huge, _, _) = try await fullResponse(h, controlRequest("PUT", "/greed/v1/config", body: big))
            #expect(huge == 413)
        }

        @Test func thePairRouteIsGone() async throws {
            let h = try await makeHarness()
            defer { Task { await h.stop() } }
            let (status, _, _) = try await fullResponse(h, controlRequest("GET", "/greed/v1/pair"))
            #expect(status == 404, "an old Mac asking gets the router's ordinary unknown-route answer")
        }

        @Test func aLanPeerGetsOnlyPingStatusAndTime() async throws {
            var sec = SecurityConfig.simulatorDefault
            sec.lanAccess = .on
            let lan = try await makeHarness(security: sec, peer: { _ in GreedProtocol.IPAddress(string: "10.0.0.7") }, labMode: true)
            defer { Task { await lan.stop() } }
            for path in ["ping", "status", "time"] {
                let (status, _, _) = try await fullResponse(lan, controlRequest("GET", "/greed/v1/\(path)"))
                #expect(status == 200, "\(path)")
            }
            let lab = String(decoding: try GreedJSON.encode(LabConfig.simulatorDefault), as: UTF8.self)
            let mutating: [(String, String, String?)] = [
                ("GET", "survey", nil), ("GET", "log", nil), ("GET", "export", nil), ("GET", "config", nil),
                ("PUT", "config", lab), ("POST", "mark", #"{"label":"x"}"#), ("POST", "selftest", nil),
            ]
            for (method, path, body) in mutating {
                let request = body.map { controlRequest(method, "/greed/v1/\(path)", body: $0) } ?? controlRequest(method, "/greed/v1/\(path)")
                let (status, _, reply) = try await fullResponse(lan, request)
                #expect(status == 403, "\(method) \(path)")
                #expect(String(decoding: reply, as: UTF8.self).contains("loopback only"), "\(method) \(path)")
            }
            #expect(lan.provider.appliedLabConfigs.isEmpty, "a LAN peer changed the lab config")
            #expect(await lan.snapshot().lab == .simulatorDefault)
            #expect(await lan.snapshot().security == sec)
        }

        @Test func theSameRoutesAnswerOnTheCable() async throws {
            let h = try await makeHarness(labMode: true)
            defer { Task { await h.stop() } }
            for (method, path) in [("GET", "survey"), ("GET", "log"), ("GET", "export"), ("GET", "config")] {
                let (status, _, _) = try await fullResponse(h, controlRequest(method, "/greed/v1/\(path)"))
                #expect(status == 200, "\(path)")
            }
        }

        @Test func markLogExportTimeSurveyAndSelftest() async throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("greed-proxy-tests-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let log = LogStore(directory: dir)
            let provider = StandaloneControlProvider(log: log)
            let engine = ProxyEngine(provider: provider, log: log)
            try await engine.start(ProxyConfiguration(port: 0, lab: .simulatorDefault, security: .simulatorDefault, instanceID: "x", limits: .fast))
            defer { Task { await engine.stop() } }
            var port: UInt16 = 0
            for _ in 0..<300 where port == 0 {
                port = await engine.snapshot().listener.port ?? 0
                try await Task.sleep(for: .milliseconds(10))
            }
            let h = Harness(engine: engine, port: port, provider: provider)

            let (mark, _, _) = try await fullResponse(h, controlRequest("POST", "/greed/v1/mark", body: #"{"label":"phase-two"}"#))
            #expect(mark == 200)
            let (badMark, _, _) = try await fullResponse(h, controlRequest("POST", "/greed/v1/mark", body: #"{"label":""}"#))
            #expect(badMark == 400)

            let (logStatus, _, logBody) = try await fullResponse(h, controlRequest("GET", "/greed/v1/log?since=0"))
            #expect(logStatus == 200)
            let entries = try GreedJSON.decode(LogResponse.self, from: logBody)
            #expect(entries.entries.contains { $0.message == "phase-two" })
            let (badSince, _, _) = try await fullResponse(h, controlRequest("GET", "/greed/v1/log?since=abc"))
            #expect(badSince == 400)

            let (exportStatus, exportHead, exportBody) = try await fullResponse(h, controlRequest("GET", "/greed/v1/export"))
            #expect(exportStatus == 200)
            #expect(exportHead.contains("application/x-ndjson"))
            #expect(String(decoding: exportBody, as: UTF8.self).contains("phase-two"))

            let (timeStatus, _, timeBody) = try await fullResponse(h, controlRequest("GET", "/greed/v1/time"))
            #expect(timeStatus == 200)
            let t = try GreedJSON.decode(TimeResponse.self, from: timeBody)
            #expect(t.continuousNanos >= t.suspendingNanos)

            let (surveyStatus, _, surveyBody) = try await fullResponse(h, controlRequest("GET", "/greed/v1/survey"))
            #expect(surveyStatus == 200)
            #expect(try GreedJSON.decode(SurveyResponse.self, from: surveyBody).interfaces.contains { $0.functionalType == "loopback" })

            let (selftest, _, _) = try await fullResponse(h, controlRequest("POST", "/greed/v1/selftest", body: ""))
            #expect(selftest == 501)
        }

        @Test func controlRouterRunsWithoutSocketsToo() async throws {
            let router = ControlRouter(provider: StandaloneControlProvider())
            let snap = EngineSnapshot(
                listener: ListenerStatus(state: .ready, bindStrategy: .loopbackOnly, restarts: 0, port: 1),
                sessions: SessionCounts(active: 0, total: 0, refused: 0), refusedByReason: [:], dialFailures: [:],
                egressInterfaces: [:], bytesUp: 0, bytesDown: 0, upBytesPerSecond: 0, downBytesPerSecond: 0,
                cellular: .unknown, lab: .simulatorDefault, security: .simulatorDefault, uptimeSeconds: 1,
                suspensionCount: 0, deviceSleepCount: 0, lastSuspensionGapSeconds: nil,
                learnedNAT64Prefixes: []
            )
            let ctx = ControlContext(snapshot: snap, instanceID: "i", pingSequence: 7, uptimeNanos: 99)
            guard case .complete(let head) = HTTPHeadParser.parse(Array(controlRequest("GET", "/greed/v1/ping").utf8)) else {
                Issue.record("head did not parse")
                return
            }
            let box = ReplyBox()
            router.handle(ControlRequest(head: head, body: []), peer: .loopback, context: ctx, applyLab: { _ in }, reply: { box.set($0) })
            let reply = try #require(box.value)
            #expect(httpStatus(Data(reply)) == 200)
            #expect(try GreedJSON.decode(PingResponse.self, from: httpBody(Data(reply))).seq == 7)
        }

        private func routed(_ provider: any ControlProvider, _ request: String, sessions: SessionCounts = SessionCounts(active: 0, total: 0, refused: 0)) throws -> Data {
            let router = ControlRouter(provider: provider)
            let snap = EngineSnapshot(
                listener: ListenerStatus(state: .ready, bindStrategy: .loopbackOnly, restarts: 0, port: 1),
                sessions: sessions, refusedByReason: [:], dialFailures: [:],
                egressInterfaces: [:], bytesUp: 0, bytesDown: 0, upBytesPerSecond: 0, downBytesPerSecond: 0,
                cellular: .unknown, lab: .simulatorDefault, security: .simulatorDefault, uptimeSeconds: 1,
                suspensionCount: 0, deviceSleepCount: 0, lastSuspensionGapSeconds: nil,
                learnedNAT64Prefixes: []
            )
            let ctx = ControlContext(snapshot: snap, instanceID: "i", pingSequence: 1, uptimeNanos: 1)
            guard case .complete(let head) = HTTPHeadParser.parse(Array(request.utf8)) else {
                Issue.record("head did not parse")
                return Data()
            }
            let box = ReplyBox()
            router.handle(ControlRequest(head: head, body: []), peer: .loopback, context: ctx, applyLab: { _ in }, reply: { box.set($0) })
            return Data(try #require(box.value))
        }

        @Test func statusReportsTheRefusalBreakdown() throws {
            let sessions = SessionCounts(
                active: 1, total: 20, refused: 5,
                refusedByReason: ["handshakeTimeout": 3, "targetGuard": 2], guardRefusedByClass: ["benchmarking": 2]
            )
            let data = try routed(StandaloneControlProvider(), controlRequest("GET", "/greed/v1/status"), sessions: sessions)
            #expect(httpStatus(data) == 200)
            let status = try GreedJSON.decode(StatusResponse.self, from: httpBody(data))
            #expect(status.sessions == sessions)
            let json = try JSONSerialization.jsonObject(with: httpBody(data)) as! [String: Any]
            let wire = json["sessions"] as! [String: Any]
            #expect((wire["refusedByReason"] as? [String: Int]) == ["handshakeTimeout": 3, "targetGuard": 2])
        }

        @Test func selftestPassesTheQueryOptionsToTheProvider() throws {
            let provider = RecordingSelftestProvider()
            let asked = try routed(provider, controlRequest("POST", "/greed/v1/selftest?speed=1&speedBytes=5000000&speedSeconds=8"))
            #expect(httpStatus(asked) == 200)
            let bare = try routed(provider, controlRequest("POST", "/greed/v1/selftest"))
            #expect(httpStatus(bare) == 200)
            #expect(provider.requests == [SelftestRequest(speed: true, speedBytes: 5_000_000, speedSeconds: 8), SelftestRequest()])
        }

        @Test func aProviderThatIgnoresTheOptionsStillGetsTheOldCall() throws {
            // StandaloneControlProvider only implements the old method; the default forwards to it.
            let data = try routed(StandaloneControlProvider(), controlRequest("POST", "/greed/v1/selftest?speed=1"))
            #expect(httpStatus(data) == 501)
        }
    }
}

private final class RecordingSelftestProvider: ControlProvider {
    private let seen = Mutex<[SelftestRequest]>([])
    var requests: [SelftestRequest] { seen.withLock { $0 } }
    var labMode: Bool { false }
    func phoneStatus() -> PhoneStatusFields { PhoneStatusFields() }
    func labConfigApplied(_ lab: LabConfig) {}
    func recordMark(_ label: String) {}
    func logEntries(since: UInt64, limit: Int) -> LogResponse { LogResponse(entries: [], lastSequence: since) }
    func exportLog() -> [UInt8] { [] }
    func survey() -> SurveyResponse { SurveyResponse(interfaces: [], hotspotActive: false) }
    func runSelftest(reply: @escaping @Sendable (ControlResponse) -> Void) { runSelftest(request: SelftestRequest(), reply: reply) }
    func runSelftest(request: SelftestRequest, reply: @escaping @Sendable (ControlResponse) -> Void) {
        seen.withLock { $0.append(request) }
        reply(ControlResponse(body: Array("{}".utf8)))
    }
}

final class ReplyBox: Sendable {
    private let v = Mutex<[UInt8]?>(nil)
    func set(_ b: [UInt8]) { v.withLock { $0 = b } }
    var value: [UInt8]? { v.withLock { $0 } }
}
