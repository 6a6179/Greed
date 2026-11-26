import Foundation
import Testing

@testable import GreedHelperProtocol

@Suite struct ParsingTests {
    private func parse(_ json: String) throws -> HelperEnvelope { try HelperRequestParser.parse(Data(json.utf8)) }

    private func code(_ json: String) -> HelperErrorCode? {
        do {
            _ = try parse(json)
            return nil
        } catch {
            return (error as? HelperProtocolError)?.code
        }
    }

    @Test func everyVerbRoundTripsThroughTheEncoder() throws {
        let requests: [HelperRequest] = [
            .hello(clientVersion: "1.0.0"), .ping, .status,
            .proxyEnable(try ProxyParams(socksPort: 47080, extraBypass: ["corp.example", "10.1.0.0/16"])),
            .proxyDisable, .tunnelUp(try TunnelParams(socksPort: 47080)), .tunnelDown, .restore, .uninstall,
        ]
        for (i, request) in requests.enumerated() {
            let body = try HelperEnvelope(id: i, request: request).encodedBody()
            let parsed = try HelperRequestParser.parse(body)
            #expect(parsed == HelperEnvelope(id: i, request: request))
        }
    }

    @Test func verbNamesMatchTheContract() {
        #expect(HelperVerb.allCases.map(\.rawValue).sorted() == ["hello", "ping", "proxy.disable", "proxy.enable", "restore", "status", "tunnel.down", "tunnel.up", "uninstall"])
    }

    @Test func onlyEnableAndUpNeedACompatibleVersion() {
        #expect(HelperVerb.allCases.filter(\.needsCompatibleVersion).map(\.rawValue).sorted() == ["proxy.enable", "tunnel.up"])
    }

    @Test(arguments: [
        (#"{"id":1,"verb":"nope"}"#, HelperErrorCode.unknownVerb),
        (#"{"id":1}"#, .badRequest),
        (#"{"verb":"ping"}"#, .badRequest),
        (#"{"id":"1","verb":"ping"}"#, .badRequest),
        (#"{"id":1.5,"verb":"ping"}"#, .badRequest),
        (#"{"id":1,"verb":7}"#, .badRequest),
        (#"[1,2]"#, .badRequest),
        (#"not json"#, .badRequest),
        (#"{"id":1,"verb":"ping","extra":true}"#, .badRequest),
        (#"{"id":1,"verb":"ping","params":{"x":1}}"#, .badParams),
        (#"{"id":1,"verb":"ping","params":[]}"#, .badParams),
        (#"{"id":1,"verb":"restore","params":{"path":"/tmp/x"}}"#, .badParams),
        (#"{"id":1,"verb":"hello","params":{}}"#, .badParams),
        (#"{"id":1,"verb":"hello","params":{"clientVersion":"x.y"}}"#, .badParams),
        (#"{"id":1,"verb":"hello","params":{"clientVersion":"1.0.0","extra":1}}"#, .badParams),
        (#"{"id":1,"verb":"tunnel.up","params":{}}"#, .badParams),
        (#"{"id":1,"verb":"tunnel.up","params":{"socksPort":"47080"}}"#, .badParams),
        (#"{"id":1,"verb":"tunnel.up","params":{"socksPort":47080.5}}"#, .badParams),
        (#"{"id":1,"verb":"tunnel.up","params":{"socksPort":47080,"config":"x"}}"#, .badParams),
        (#"{"id":1,"verb":"tunnel.up","params":{"socksPort":80}}"#, .badParams),
        (#"{"id":1,"verb":"proxy.enable","params":{"socksPort":47080,"extraBypass":"a"}}"#, .badParams),
        (#"{"id":1,"verb":"proxy.enable","params":{"socksPort":47080,"extraBypass":[1]}}"#, .badParams),
        (#"{"id":1,"verb":"proxy.enable","params":{"socksPort":47080,"extraBypass":["*"]}}"#, .badParams),
        (#"{"id":1,"verb":"proxy.enable","params":{"socksPort":47080,"host":"10.0.0.1"}}"#, .badParams),
    ])
    func rejects(json: String, expected: HelperErrorCode) {
        #expect(code(json) == expected)
    }

    @Test func aRejectedRequestStillCarriesItsIDWhenReadable() {
        let error = #expect(throws: HelperProtocolError.self) { try parse(#"{"id":77,"verb":"tunnel.up","params":{"socksPort":1}}"#) }
        #expect(error?.requestID == 77)
    }

    @Test func nullParamsAreTreatedAsAbsent() throws {
        #expect(try parse(#"{"id":3,"verb":"ping","params":null}"#).request == .ping)
    }

    @Test func extraBypassMayBeOmittedOrNull() throws {
        let a = try parse(#"{"id":1,"verb":"proxy.enable","params":{"socksPort":47080}}"#)
        let b = try parse(#"{"id":1,"verb":"proxy.enable","params":{"socksPort":47080,"extraBypass":null}}"#)
        #expect(a == b)
        #expect(a.request == .proxyEnable(try ProxyParams(socksPort: 47080)))
    }

    @Test func versionParsing() {
        #expect(HelperValidation.majorVersion(of: "1") == 1)
        #expect(HelperValidation.majorVersion(of: "2.0") == 2)
        #expect(HelperValidation.majorVersion(of: "12.3.4") == 12)
        for bad in ["", "a", "1.", ".1", "1.2.3.4", "1.x", "-1", "1 .0", "٣"] {
            #expect(HelperValidation.majorVersion(of: bad) == nil, "\(bad)")
        }
    }

    @Test func responsesRoundTripAndOmitNils() throws {
        let state = HelperState(mode: .tunnel, tunnelInterface: "utun9", socksPort: 47080, journal: JournalStatus(present: false, serviceCount: 0))
        let ok = HelperResponse(id: 4, result: HelperResult(helperVersion: "1.0.0", compatible: true, state: state))
        let frame = try ok.encodedFrame()
        var decoder = FrameDecoder()
        decoder.append(frame)
        let decoded = try HelperResponse.decode(try #require(try decoder.next()))
        #expect(decoded == ok)
        let json = String(decoding: frame.dropFirst(4), as: UTF8.self)
        #expect(!json.contains("null"))

        let failure = HelperResponse(id: nil, error: HelperErrorBody(code: .conflict, message: "m", conflicts: [ConflictReport(kind: .foreignDefaultRoute, interface: "utun3", culprit: "Tailscale", detail: "d")]))
        #expect(try HelperResponse.decode(Data(try JSONEncoder().encode(failure))) == failure)
    }

    @Test func failPolicyCoversEveryModeAndEvent() {
        for mode in FailPolicy.Mode.allCases {
            for event in FailPolicy.Event.allCases {
                #expect(FailPolicy.entry(mode, event) != nil, "\(mode) \(event)")
            }
        }
        #expect(FailPolicy.entry(.tunnel, .phoneUnavailable)?.behaviour == .failsClosed)
        #expect(FailPolicy.entry(.tunnel, .appCrash)?.behaviour == .failsOpen)
        #expect(FailPolicy.entry(.proxy, .appQuit)?.behaviour == .failsOpen)
    }

    @Test func automaticRestoreReasons() {
        #expect(RestoreReason.requested.isAutomatic == false)
        for r in RestoreReason.allCases where r != .requested { #expect(r.isAutomatic) }
    }
}
