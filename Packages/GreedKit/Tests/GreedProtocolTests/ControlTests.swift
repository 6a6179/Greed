import Foundation
import GreedProtocol
import Testing

private func head(_ lines: String...) -> HTTPHead {
    let raw = bytes(lines.joined(separator: "\r\n") + "\r\n\r\n")
    guard case .complete(let h) = HTTPHeadParser.parse(raw) else { fatalError("fixture did not parse: \(lines)") }
    return h
}

@Suite("Control request validation")
struct ControlValidationTests {
    static let good = ["GET /greed/v1/status HTTP/1.1", "Host: 127.0.0.1:41080", "X-Greed: 1"]

    @Test func wellFormedRequestsPass() {
        for host in ["127.0.0.1", "127.0.0.1:41080", "localhost", "localhost:1", "LOCALHOST:41080", "[::1]", "[::1]:41080"] {
            let h = head("GET /greed/v1/ping HTTP/1.1", "Host: \(host)", "X-Greed: 1")
            #expect(ControlValidation.validate(h) == .allowed, "\(host)")
        }
        let h = head("GET /greed/v1/ping HTTP/1.1", "host: localhost", "x-greed: 1", "User-Agent: greedctl")
        #expect(ControlValidation.validate(h) == .allowed, "header names are case-insensitive")
    }

    @Test func matrix() {
        typealias Case = (String, [String], ControlValidation.Reason)
        let get = "GET /greed/v1/status HTTP/1.1"
        let cases: [Case] = [
            ("no X-Greed", [get, "Host: 127.0.0.1"], .missingControlHeader),
            ("X-Greed 0", [get, "Host: 127.0.0.1", "X-Greed: 0"], .wrongControlHeaderValue),
            ("X-Greed empty", [get, "Host: 127.0.0.1", "X-Greed:"], .wrongControlHeaderValue),
            ("X-Greed true", [get, "Host: 127.0.0.1", "X-Greed: true"], .wrongControlHeaderValue),
            ("X-Greed twice", [get, "Host: 127.0.0.1", "X-Greed: 1", "X-Greed: 1"], .wrongControlHeaderValue),
            ("no Host", [get, "X-Greed: 1"], .missingHost),
            ("two Hosts", [get, "Host: 127.0.0.1", "Host: localhost", "X-Greed: 1"], .duplicateHost),
            ("rebinding host", [get, "Host: attacker.example", "X-Greed: 1"], .hostNotAllowed),
            ("rebinding host with port", [get, "Host: attacker.example:41080", "X-Greed: 1"], .hostNotAllowed),
            ("suffix trick", [get, "Host: localhost.attacker.example", "X-Greed: 1"], .hostNotAllowed),
            ("prefix trick", [get, "Host: 127.0.0.1.attacker.example", "X-Greed: 1"], .hostNotAllowed),
            ("other loopback", [get, "Host: 127.0.0.2", "X-Greed: 1"], .hostNotAllowed),
            ("LAN address", [get, "Host: 192.168.1.5:41080", "X-Greed: 1"], .hostNotAllowed),
            ("v6 other", [get, "Host: [::2]", "X-Greed: 1"], .hostNotAllowed),
            ("unbracketed v6", [get, "Host: ::1", "X-Greed: 1"], .hostNotAllowed),
            ("junk port", [get, "Host: 127.0.0.1:abc", "X-Greed: 1"], .hostNotAllowed),
            ("empty port", [get, "Host: 127.0.0.1:", "X-Greed: 1"], .hostNotAllowed),
            ("empty Host", [get, "Host:", "X-Greed: 1"], .hostNotAllowed),
            ("userinfo-ish", [get, "Host: 127.0.0.1@attacker.example", "X-Greed: 1"], .hostNotAllowed),
            ("Origin", [get, "Host: 127.0.0.1", "X-Greed: 1", "Origin: https://attacker.example"], .originPresent),
            ("Origin null", [get, "Host: 127.0.0.1", "X-Greed: 1", "origin: null"], .originPresent),
            ("Sec-Fetch-Site", [get, "Host: 127.0.0.1", "X-Greed: 1", "Sec-Fetch-Site: cross-site"], .fetchMetadataPresent),
            ("Sec-Fetch-Mode", [get, "Host: 127.0.0.1", "X-Greed: 1", "sec-fetch-mode: cors"], .fetchMetadataPresent),
            ("Sec-Fetch-Dest", [get, "Host: 127.0.0.1", "X-Greed: 1", "SEC-FETCH-DEST: empty"], .fetchMetadataPresent),
            ("Origin wins over missing header", [get, "Host: 127.0.0.1", "Origin: x"], .originPresent),
        ]
        for (name, lines, reason) in cases {
            let raw = bytes(lines.joined(separator: "\r\n") + "\r\n\r\n")
            guard case .complete(let h) = HTTPHeadParser.parse(raw) else { Issue.record("fixture \(name) did not parse"); continue }
            #expect(ControlValidation.validate(h) == .forbidden(reason), "\(name)")
        }
    }

    @Test func hostNameExtraction() {
        #expect(ControlValidation.hostName(fromHostHeader: "127.0.0.1:41080") == "127.0.0.1")
        #expect(ControlValidation.hostName(fromHostHeader: " localhost ") == "localhost")
        #expect(ControlValidation.hostName(fromHostHeader: "[::1]:80") == "[::1]")
        #expect(ControlValidation.hostName(fromHostHeader: "[::1") == nil)
        #expect(ControlValidation.hostName(fromHostHeader: "[::1]x") == nil)
        #expect(ControlValidation.hostName(fromHostHeader: "a:b:c") == nil)
        #expect(ControlValidation.hostName(fromHostHeader: "") == nil)
    }

    @Test func requestValidatesThroughTheMachine() {
        var m = HandshakeMachine()
        guard case .control(let req) = m.receive(http(Self.good[0], Self.good[1], Self.good[2])) else { Issue.record("expected control"); return }
        #expect(req.validate() == .allowed)
        #expect(req.resolve() == .route(.status))
    }
}

@Suite("Control routes")
struct ControlRouteTests {
    @Test func resolveTable() {
        let table: [(String, String, ControlRouteMatch)] = [
            ("GET", "/greed/v1/ping", .route(.ping)),
            ("GET", "/greed/v1/status", .route(.status)),
            ("GET", "/greed/v1/survey", .route(.survey)),
            ("POST", "/greed/v1/selftest", .route(.selftest)),
            ("GET", "/greed/v1/config", .route(.config)),
            ("PUT", "/greed/v1/config", .route(.config)),
            ("POST", "/greed/v1/mark", .route(.mark)),
            ("GET", "/greed/v1/log", .route(.log)),
            ("GET", "/greed/v1/export", .route(.export)),
            ("GET", "/greed/v1/pair", .notFound),
            ("GET", "/greed/v1/time", .route(.time)),
            ("POST", "/greed/v1/status", .methodNotAllowed(allowed: ["GET"])),
            ("GET", "/greed/v1/selftest", .methodNotAllowed(allowed: ["POST"])),
            ("DELETE", "/greed/v1/config", .methodNotAllowed(allowed: ["GET", "PUT"])),
            ("GET", "/greed/v1/unknown", .notFound),
            ("GET", "/greed/v1/", .notFound),
            ("GET", "/greed/v1/status/", .notFound),
            ("GET", "/greed/v1/STATUS", .notFound),
            ("GET", "/greed/status", .notFound),
            ("GET", "/status", .notFound),
        ]
        for (method, path, expected) in table {
            #expect(ControlAPI.resolve(method: method, path: path) == expected, "\(method) \(path)")
        }
    }

    @Test func everyRouteIsListedWithItsPath() {
        #expect(Set(ControlRoute.allCases.map(\.rawValue)) == ["ping", "status", "survey", "selftest", "config", "mark", "log", "export", "time"])
        for route in ControlRoute.allCases {
            #expect(route.path == "/greed/v1/" + route.rawValue)
            #expect(ControlAPI.resolve(method: route.allowedMethods[0], path: route.path) == .route(route))
        }
        // A device on the hotspot gets what the Mac's link needs over it and nothing else.
        #expect(ControlRoute.allCases.filter { !$0.loopbackOnly } == [.ping, .status, .time])
    }

    @Test func queryParsing() {
        let h = head("GET /greed/v1/log?since=12&limit=5&name=a%20b+c&flag&=x HTTP/1.1")
        let req = ControlRequest(head: h, body: [])
        #expect(req.path == "/greed/v1/log")
        #expect(req.query == ["since": "12", "limit": "5", "name": "a b c", "flag": ""])
        #expect(ControlRequest(head: head("GET /greed/v1/log HTTP/1.1"), body: []).query.isEmpty)
        #expect(ControlRequest(head: head("GET /greed/v1/log?bad=%zz%4 HTTP/1.1"), body: []).query["bad"] == "%zz%4")
        #expect(req.resolve() == .route(.log))
    }
}

@Suite("Selftest request")
struct SelftestRequestTests {
    private func parse(_ target: String) -> SelftestRequest {
        SelftestRequest(query: ControlRequest(head: head(target), body: []).query)
    }

    @Test func aBareRequestMeansNoSpeedTest() {
        #expect(parse("POST /greed/v1/selftest HTTP/1.1") == SelftestRequest())
        #expect(!parse("POST /greed/v1/selftest HTTP/1.1").speed)
        #expect(!parse("POST /greed/v1/selftest?speedBytes=5000000 HTTP/1.1").speed, "sizes alone do not turn it on")
        #expect(!parse("POST /greed/v1/selftest?speed=0 HTTP/1.1").speed)
        #expect(SelftestRequest().queryString == nil, "a request without speed adds nothing to the target")
    }

    @Test func speedItemsAreParsedAndClamped() {
        let r = parse("POST /greed/v1/selftest?speed=1&speedBytes=5000000&speedSeconds=8 HTTP/1.1")
        #expect(r == SelftestRequest(speed: true, speedBytes: 5_000_000, speedSeconds: 8))
        #expect(parse("POST /greed/v1/selftest?speed=1 HTTP/1.1") == SelftestRequest(speed: true))
        let big = parse("POST /greed/v1/selftest?speed=1&speedBytes=999999999&speedSeconds=999 HTTP/1.1")
        #expect(big.speedBytes == 50_000_000 && big.speedSeconds == 20)
        let small = parse("POST /greed/v1/selftest?speed=1&speedBytes=1&speedSeconds=0 HTTP/1.1")
        #expect(small.speedBytes == 1_000_000 && small.speedSeconds == 3)
        let junk = parse("POST /greed/v1/selftest?speed=1&speedBytes=lots&speedSeconds=%zz HTTP/1.1")
        #expect(junk == SelftestRequest(speed: true), "unreadable numbers fall back to the defaults")
    }

    @Test func theQueryStringRoundTrips() throws {
        let r = SelftestRequest(speed: true, speedBytes: 7_000_000, speedSeconds: 9)
        let query = try #require(r.queryString)
        #expect(query == "speed=1&speedBytes=7000000&speedSeconds=9")
        #expect(parse("POST /greed/v1/selftest?\(query) HTTP/1.1") == r)
    }
}

@Suite("Control DTOs")
struct ControlModelTests {
    static let status = StatusResponse(
        appVersion: "1.2.3", gitSHA: "abcdef123456", instanceID: "inst-1", isSimulator: false, uptimeSeconds: 12.5,
        appState: .background,
        listener: ListenerStatus(state: .ready, bindStrategy: .wildcardNoCellular, restarts: 2, port: 41080),
        sessions: SessionCounts(active: 3, total: 40, refused: 1), bytesUp: 1000, bytesDown: 2000,
        keepalive: KeepaliveStatus(
            foregroundHold: KeepaliveLayerStatus(enabled: true, phase: .running),
            silentAudio: KeepaliveLayerStatus(enabled: true, phase: .interrupted, detail: "route change", interruptions: 1),
            location: KeepaliveLayerStatus(enabled: false, phase: .unavailable, detail: "background mode stripped")
        ),
        lastSuspensionGapSeconds: nil, suspensionCount: 0, egressPolicy: .cellularRequired,
        cellular: CellularStatus(status: .satisfied, interfaceName: "pdp_ip0", supportsIPv4: false, supportsIPv6: true),
        hotspotActive: false, labMode: false, lanAccess: .off, bundleID: "x.y.z", signingExpiry: nil,
        backgroundModes: ["audio", "location"]
    )

    @Test func statusCarriesEveryContractField() throws {
        let json = try JSONSerialization.jsonObject(with: Data(GreedJSON.encode(Self.status))) as! [String: Any]
        let required = [
            "apiVersion", "appVersion", "gitSHA", "instanceID", "isSimulator", "uptimeSeconds", "appState", "listener", "sessions",
            "bytesUp", "bytesDown", "keepalive", "lastSuspensionGapSeconds", "suspensionCount", "egressPolicy", "cellular",
            "hotspotActive", "labMode", "lanAccess", "bundleID", "signingExpiry", "backgroundModes",
        ]
        for key in required { #expect(json[key] != nil, "missing \(key)") }
        #expect(json["apiVersion"] as? Int == Wire.apiVersion)
        #expect(json["signingExpiry"] is NSNull, "null when there is no profile")
        #expect(json["lastSuspensionGapSeconds"] is NSNull)
        let listener = json["listener"] as! [String: Any]
        for key in ["state", "bindStrategy", "restarts"] { #expect(listener[key] != nil, "listener.\(key)") }
        let sessions = json["sessions"] as! [String: Any]
        for key in ["active", "total", "refused"] { #expect(sessions[key] != nil, "sessions.\(key)") }
        let keepalive = json["keepalive"] as! [String: Any]
        for key in ["foregroundHold", "silentAudio", "location"] { #expect(keepalive[key] != nil, "keepalive.\(key)") }
        let cellular = json["cellular"] as! [String: Any]
        for key in ["status", "interfaceName", "supportsIPv4", "supportsIPv6"] { #expect(cellular[key] != nil, "cellular.\(key)") }
        #expect(cellular["unsatisfiedReason"] == nil, "nested optionals are omitted when nil")
    }

    @Test func statusRoundTrips() throws {
        var s = Self.status
        s.signingExpiry = "2030-01-01T00:00:00Z"
        s.lastSuspensionGapSeconds = 31.5
        let decoded = try GreedJSON.decode(StatusResponse.self, from: GreedJSON.encode(s))
        #expect(decoded == s)
        let withoutNulls = try GreedJSON.decode(StatusResponse.self, from: GreedJSON.encode(Self.status))
        #expect(withoutNulls == Self.status)
    }

    @Test func statusFromAPhoneWithoutARefusalBreakdownStillDecodes() throws {
        var json = try JSONSerialization.jsonObject(with: Data(GreedJSON.encode(Self.status))) as! [String: Any]
        json["sessions"] = ["active": 3, "total": 40, "refused": 7]
        let decoded = try GreedJSON.decode(StatusResponse.self, from: Array(JSONSerialization.data(withJSONObject: json)))
        #expect(decoded.sessions.refused == 7)
        #expect(decoded.sessions.refusedByReason == nil && decoded.sessions.guardRefusedByClass == nil)
    }

    /// What a Mac built before the breakdown decodes `sessions` into.
    private struct OldSessionCounts: Decodable, Equatable {
        var active: Int
        var total: UInt64
        var refused: UInt64
    }

    @Test func statusWithABreakdownKeepsTheOldSessionKeysAndRoundTrips() throws {
        var s = Self.status
        s.sessions = SessionCounts(
            active: 3, total: 40, refused: 9,
            refusedByReason: ["handshakeTimeout": 6, "targetGuard": 3], guardRefusedByClass: ["benchmarking": 2, "localName": 1]
        )
        let body = try GreedJSON.encode(s)
        #expect(try GreedJSON.decode(StatusResponse.self, from: body) == s)

        let json = try JSONSerialization.jsonObject(with: Data(body)) as! [String: Any]
        let sessions = json["sessions"] as! [String: Any]
        let old = try JSONDecoder().decode(OldSessionCounts.self, from: JSONSerialization.data(withJSONObject: sessions))
        #expect(old == OldSessionCounts(active: 3, total: 40, refused: 9))

        // Nothing refused: the new keys are not sent at all.
        let quiet = try JSONSerialization.jsonObject(with: Data(GreedJSON.encode(Self.status))) as! [String: Any]
        let quietSessions = quiet["sessions"] as! [String: Any]
        #expect(quietSessions["refusedByReason"] == nil && quietSessions["guardRefusedByClass"] == nil)
    }

    @Test func theTwoSeparateSigningDatesAreOptionalAndUnknownKeysAreIgnored() throws {
        var s = Self.status
        s.signingExpiry = "2030-01-01T00:00:00Z"
        s.profileExpiry = "2030-01-08T00:00:00Z"
        s.certificateExpiry = "2030-01-01T00:00:00Z"
        let json = try JSONSerialization.jsonObject(with: Data(GreedJSON.encode(s))) as! [String: Any]
        #expect(json["profileExpiry"] as? String == "2030-01-08T00:00:00Z")
        #expect(json["certificateExpiry"] as? String == "2030-01-01T00:00:00Z")
        #expect(try GreedJSON.decode(StatusResponse.self, from: GreedJSON.encode(s)) == s)
        #expect(Wire.apiVersion == 1, "the optional fields do not change the API version")

        // A body from a build that predates the fields decodes, with both nil.
        var old = json
        old["profileExpiry"] = nil
        old["certificateExpiry"] = nil
        let oldDecoded = try GreedJSON.decode(StatusResponse.self, from: Array(JSONSerialization.data(withJSONObject: old)))
        #expect(oldDecoded.profileExpiry == nil && oldDecoded.certificateExpiry == nil)
        #expect(oldDecoded.signingExpiry == "2030-01-01T00:00:00Z")

        // And a body with a key this build has never heard of decodes too.
        var future = json
        future["somethingNewerStill"] = ["a": 1]
        #expect(try GreedJSON.decode(StatusResponse.self, from: Array(JSONSerialization.data(withJSONObject: future))) == s)
        // Without a profile the two keys are simply absent.
        let none = try JSONSerialization.jsonObject(with: Data(GreedJSON.encode(Self.status))) as! [String: Any]
        #expect(none["profileExpiry"] == nil && none["certificateExpiry"] == nil)
    }

    @Test func configRoundTripsAndDefaults() throws {
        for lab in [LabConfig.deviceDefault, .simulatorDefault] {
            #expect(try GreedJSON.decode(LabConfig.self, from: GreedJSON.encode(lab)) == lab)
        }
        for sec in [SecurityConfig.deviceDefault, .simulatorDefault] {
            #expect(try GreedJSON.decode(SecurityConfig.self, from: GreedJSON.encode(sec)) == sec)
        }
        let response = ConfigResponse(labMode: true, lab: .deviceDefault, security: .deviceDefault)
        #expect(try GreedJSON.decode(ConfigResponse.self, from: GreedJSON.encode(response)) == response)
        #expect(LabConfig.deviceDefault.egressPolicy == .cellularRequired)
        #expect(LabConfig.deviceDefault.verifyCellularOnReady)
        #expect(LabConfig.simulatorDefault.egressPolicy == .systemDefault)
        #expect(SecurityConfig.deviceDefault.bindStrategy == .wildcardNoCellular)
        #expect(SecurityConfig.simulatorDefault.bindStrategy == .loopbackOnly)
        #expect(SecurityConfig.deviceDefault.targetGuardEnabled)
        #expect(SecurityConfig.deviceDefault.lanAccess == .on)
        #expect(SecurityConfig.simulatorDefault.lanAccess == .on)
    }

    @Test func enumsUseTheContractSpellings() throws {
        func raws<T: RawRepresentable & CaseIterable>(_ t: T.Type) -> [String] where T.RawValue == String { T.allCases.map(\.rawValue) }
        #expect(raws(EgressPolicy.self) == ["cellularRequired", "wifiProhibited", "cellularInterface", "systemDefault"])
        #expect(raws(IPv4LiteralStrategy.self) == ["direct", "pref64", "gaiSynthesis", "auto"])
        #expect(raws(BindStrategy.self) == ["wildcardNoCellular", "wildcard", "loopbackOnly"])
        #expect(raws(LanAccess.self) == ["off", "open"], "on is spelled open on the wire")
        #expect(raws(KeepaliveLayer.self) == ["foregroundHold", "silentAudio", "location"])
        #expect(throws: DecodingError.self) { try GreedJSON.decode(EgressPolicy.self, from: Array("\"bogus\"".utf8)) }
    }

    @Test func lanAccessEncodesExactlyOffAndOpen() throws {
        #expect(String(decoding: try GreedJSON.encode([LanAccess.off, .on]), as: UTF8.self) == #"["off","open"]"#)
    }

    @Test func lanAccessDecodesEverySpellingAndNeverThrows() throws {
        func decode(_ json: String) throws -> LanAccess { try GreedJSON.decode([LanAccess].self, from: Array(json.utf8))[0] }
        #expect(try decode(#"["off"]"#) == .off)
        #expect(try decode(#"["open"]"#) == .on)
        #expect(try decode(#"["authenticated"]"#) == .on)
        #expect(try decode(#"["on"]"#) == .on)
        #expect(try decode(#"["bogus"]"#) == .off)
        #expect(try decode(#"[""]"#) == .off)
        #expect(try decode("[7]") == .off)
        #expect(try decode("[null]") == .off)
        #expect(try decode(#"[{"a":1}]"#) == .off)
    }

    @Test func aStatusCarryingAnySpellingStillDecodes() throws {
        let base = String(decoding: try GreedJSON.encode(Self.status), as: UTF8.self)
        #expect(base.contains(#""lanAccess":"off""#))
        for (spelling, expected) in [("off", LanAccess.off), ("open", .on), ("authenticated", .on), ("on", .on), ("garbage", .off)] {
            let json = base.replacingOccurrences(of: #""lanAccess":"off""#, with: #""lanAccess":"\#(spelling)""#)
            #expect(try GreedJSON.decode(StatusResponse.self, from: Array(json.utf8)).lanAccess == expected, "\(spelling)")
        }
        let on = try GreedJSON.encode(StatusResponse(
            appVersion: "1", gitSHA: "x", instanceID: "i", isSimulator: false, uptimeSeconds: 0, appState: .active,
            listener: Self.status.listener, sessions: Self.status.sessions, bytesUp: 0, bytesDown: 0, keepalive: Self.status.keepalive,
            lastSuspensionGapSeconds: nil, suspensionCount: 0, egressPolicy: .cellularRequired, cellular: .unknown,
            hotspotActive: false, labMode: false, lanAccess: .on, bundleID: "b", signingExpiry: nil, backgroundModes: []
        ))
        #expect(String(decoding: on, as: UTF8.self).contains(#""lanAccess":"open""#), "an old Mac reads this with its strict enum")
    }

    @Test func aSecurityConfigKeepsItsOtherSettingsWhateverLanAccessSays() throws {
        for spelling in ["authenticated", "open", "on", "off", "nonsense"] {
            let json = #"{"bindStrategy":"wildcard","lanAccess":"\#(spelling)","targetGuardEnabled":false}"#
            let c = try GreedJSON.decode(SecurityConfig.self, from: Array(json.utf8))
            #expect(c.bindStrategy == .wildcard && !c.targetGuardEnabled, "\(spelling)")
        }
        let authenticated = #"{"bindStrategy":"wildcard","lanAccess":"authenticated","targetGuardEnabled":false}"#
        #expect(try GreedJSON.decode(SecurityConfig.self, from: Array(authenticated.utf8)).lanAccess == .on)
        let missing = #"{"bindStrategy":"wildcard","targetGuardEnabled":false}"#
        #expect(try GreedJSON.decode(SecurityConfig.self, from: Array(missing.utf8)).lanAccess == .off)
    }

    @Test func partialLabConfigBodiesAreRejected() {
        let partial = Array(#"{"egressPolicy":"systemDefault"}"#.utf8)
        #expect(throws: DecodingError.self) { try GreedJSON.decode(LabConfig.self, from: partial) }
    }

    @Test func otherBodiesRoundTrip() throws {
        let ping = PingResponse(seq: 4, uptimeNanos: 99)
        #expect(try GreedJSON.decode(PingResponse.self, from: GreedJSON.encode(ping)) == ping)
        let survey = SurveyResponse(interfaces: [InterfaceSurveyEntry(name: "lo0", index: 1, functionalType: "loopback", flags: ["up"], addresses: ["127.0.0.1/8"])], hotspotActive: false)
        #expect(try GreedJSON.decode(SurveyResponse.self, from: GreedJSON.encode(survey)) == survey)
        #expect(try GreedJSON.decode(MarkRequest.self, from: Array(#"{"label":"t0"}"#.utf8)).label == "t0")
        #expect(String(decoding: try GreedJSON.encode(ErrorResponse(error: "forbidden")), as: UTF8.self) == #"{"error":"forbidden"}"#)
        #expect(try GreedJSON.decode(TimeResponse.self, from: GreedJSON.encode(TimeResponse(continuousNanos: 1, suspendingNanos: 2, wallClock: "x"))).suspendingNanos == 2)
    }

    @Test func ipAddressCodesAsAString() throws {
        let ip = IPAddress(string: "2001:db8::1")!
        let data = try JSONEncoder().encode([ip])
        #expect(String(decoding: data, as: UTF8.self) == #"["2001:db8::1"]"#)
        #expect(try JSONDecoder().decode([IPAddress].self, from: data) == [ip])
        #expect(throws: DecodingError.self) { try JSONDecoder().decode([IPAddress].self, from: Data(#"["nope"]"#.utf8)) }
    }

    @Test func wireConstants() {
        #expect(Wire.apiVersion == 1)
        #expect(Wire.phoneProxyPort == 41080)
        #expect(Wire.macForwarderPort == 47080)
        #expect(Wire.phoneProxyPort != Wire.macForwarderPort)
        #expect(Wire.controlPathPrefix == "/greed/v1/")
        #expect(Wire.controlHeaderName == "X-Greed" && Wire.controlHeaderValue == "1")
        #expect(Wire.controlAllowedHosts == ["127.0.0.1", "localhost", "[::1]"])
        #expect(Wire.Limits.handshakeBufferCap == 16 * 1024)
        #expect(Wire.Limits.handshakeDeadline == 10 && Wire.Limits.connectTimeout == 15 && Wire.Limits.refusingDeadline == 2)
        #expect(Wire.Limits.sessionCap == 512)
        #expect(Wire.Limits.relayChunk == 128 * 1024)
    }
}
