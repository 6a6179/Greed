import Foundation
import GreedProtocol
import Testing

private func status(_ code: Int) -> [UInt8] { Replies.http(status: code) }

@Suite("HTTP CONNECT")
struct HTTPConnectTests {
    @Test func connectWithDomain() {
        let msg = http("CONNECT example.com:443 HTTP/1.1", "Host: example.com:443", "Proxy-Connection: keep-alive")
        expectConsistent(msg, kind: .proxy(.httpConnect, target("example.com", 443), upstreamHead: []), client: [])
        expectPrefixesWait(msg)
    }

    @Test func connectWithBracketedIPv6() {
        let msg = http("CONNECT [2001:db8::1]:8443 HTTP/1.1", "Host: [2001:db8::1]:8443")
        expectConsistent(msg, kind: .proxy(.httpConnect, target("2001:db8::1", 8443), upstreamHead: []), client: [])
    }

    @Test func connectWithIPv4Literal() {
        expectConsistent(http("CONNECT 93.184.216.34:443 HTTP/1.0"), kind: .proxy(.httpConnect, target("93.184.216.34", 443), upstreamHead: []), client: [])
    }

    @Test func tlsClientHelloAfterTheHeadIsSurfaced() {
        let hello: [UInt8] = [0x16, 0x03, 0x01, 0x02, 0x00, 0x01]
        let run = feed([http("CONNECT example.com:443 HTTP/1.1") + hello])
        #expect(run.payload == hello)
        expectConsistent(http("CONNECT example.com:443 HTTP/1.1"), trailer: hello, kind: .proxy(.httpConnect, target("example.com", 443), upstreamHead: []), client: [])
    }

    @Test func missingOrBadPortIsA400() {
        for authority in ["example.com", "example.com:", "example.com:0", "example.com:70000", "example.com:http", "[::1", "a:b:c"] {
            expectConsistent(http("CONNECT \(authority) HTTP/1.1"), kind: .reject(.invalidTarget), client: status(400))
        }
    }

    @Test func numericLookingHostIsAForbidden() {
        expectConsistent(http("CONNECT 2130706433:80 HTTP/1.1"), kind: .reject(.ambiguousTarget), client: status(403))
    }

    @Test func nonAuthorityTargetsAreA400() {
        expectConsistent(http("CONNECT /index.html HTTP/1.1"), kind: .reject(.invalidTarget), client: status(400))
        expectConsistent(http("CONNECT http://example.com:80/ HTTP/1.1"), kind: .reject(.invalidTarget), client: status(400))
    }
}

@Suite("HTTP absolute-form forwarding")
struct HTTPForwardTests {
    static func rewritten(_ s: String) -> [UInt8] { bytes(s) }

    @Test func rewritesToOriginFormWithHopByHopHeadersStripped() {
        let msg = http(
            "GET http://example.com/a/b?x=1 HTTP/1.1",
            "Host: other.example",
            "Proxy-Connection: keep-alive",
            "Connection: keep-alive, X-Foo",
            "X-Foo: bar",
            "User-Agent: t",
            "Keep-Alive: timeout=5",
            "Proxy-Authorization: Basic abc",
            "TE: trailers",
            "Upgrade: websocket",
            "Accept: */*"
        )
        let head = Self.rewritten(
            "GET /a/b?x=1 HTTP/1.1\r\nHost: example.com\r\nUser-Agent: t\r\nAccept: */*\r\nConnection: close\r\n\r\n"
        )
        expectConsistent(msg, kind: .proxy(.httpForward, target("example.com", 80), upstreamHead: head), client: [])
        expectPrefixesWait(msg)
    }

    @Test func portUserinfoQueryAndFragment() {
        let msg = http("GET http://user:pw@example.com:8080?q=1#frag HTTP/1.0", "Accept: x")
        let head = Self.rewritten("GET /?q=1 HTTP/1.1\r\nHost: example.com:8080\r\nAccept: x\r\nConnection: close\r\n\r\n")
        expectConsistent(msg, kind: .proxy(.httpForward, target("example.com", 8080), upstreamHead: head), client: [])
    }

    @Test func emptyPathBecomesSlashAndDefaultPortIsOmittedFromHost() {
        let msg = http("GET HTTP://Example.COM HTTP/1.1")
        let head = Self.rewritten("GET / HTTP/1.1\r\nHost: Example.COM\r\nConnection: close\r\n\r\n")
        expectConsistent(msg, kind: .proxy(.httpForward, target("Example.COM", 80), upstreamHead: head), client: [])
    }

    @Test func ipv6AuthorityKeepsBrackets() {
        let msg = http("GET http://[2001:db8::1]:81/x HTTP/1.1")
        let head = Self.rewritten("GET /x HTTP/1.1\r\nHost: [2001:db8::1]:81\r\nConnection: close\r\n\r\n")
        expectConsistent(msg, kind: .proxy(.httpForward, target("2001:db8::1", 81), upstreamHead: head), client: [])
    }

    @Test func bodyBytesAreSurfacedAndFramingHeadersKept() {
        let body = bytes("hello=world")
        let msg = http("POST http://example.com/submit HTTP/1.1", "Content-Length: 11", "Content-Type: text/plain")
        let head = Self.rewritten(
            "POST /submit HTTP/1.1\r\nHost: example.com\r\nContent-Length: 11\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\n"
        )
        expectConsistent(msg, trailer: body, kind: .proxy(.httpForward, target("example.com", 80), upstreamHead: head), client: [])

        var m = HandshakeMachine()
        guard case .proxy(let req) = m.receive(msg + body) else { Issue.record("expected proxy"); return }
        #expect(req.residual == body)
        #expect(req.initialUpstreamBytes == head + body)
    }

    @Test func chunkedFramingIsNotStripped() {
        let msg = http("POST http://example.com/ HTTP/1.1", "Transfer-Encoding: chunked")
        let head = Self.rewritten("POST / HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
        expectConsistent(msg, kind: .proxy(.httpForward, target("example.com", 80), upstreamHead: head), client: [])
    }

    @Test func connectionHeaderCannotRemoveFraming() {
        let msg = http("POST http://example.com/ HTTP/1.1", "Connection: Content-Length, Host", "Content-Length: 0")
        let head = Self.rewritten("POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        expectConsistent(msg, kind: .proxy(.httpForward, target("example.com", 80), upstreamHead: head), client: [])
    }

    @Test func httpsAndOtherSchemesAreA400() {
        expectConsistent(http("GET https://example.com/ HTTP/1.1"), kind: .reject(.httpUnsupportedTarget), client: status(400))
        expectConsistent(http("GET ftp://example.com/ HTTP/1.1"), kind: .reject(.httpUnsupportedTarget), client: status(400))
        expectConsistent(http("OPTIONS * HTTP/1.1"), kind: .reject(.httpUnsupportedTarget), client: status(400))
        expectConsistent(http("GET example.com HTTP/1.1"), kind: .reject(.httpUnsupportedTarget), client: status(400))
    }

    @Test func badAuthorityIsRejected() {
        expectConsistent(http("GET http:///path HTTP/1.1"), kind: .reject(.invalidTarget), client: status(400))
        expectConsistent(http("GET http://exa mple.com/ HTTP/1.1"), kind: .reject(.httpMalformed(.malformedRequestLine)), client: status(400))
        expectConsistent(http("GET http://2130706433/ HTTP/1.1"), kind: .reject(.ambiguousTarget), client: status(403))
        expectConsistent(http("GET http://example.com:0/ HTTP/1.1"), kind: .reject(.invalidTarget), client: status(400))
    }
}

@Suite("HTTP control requests and head validation")
struct HTTPControlTests {
    @Test func originFormControlRequest() {
        let msg = http("GET /greed/v1/status?x=1 HTTP/1.1", "Host: 127.0.0.1:41080", "X-Greed: 1")
        expectConsistent(msg, kind: .control(method: "GET", target: "/greed/v1/status?x=1", body: []), client: [])
        expectPrefixesWait(msg)
    }

    @Test func bodyIsWaitedForAndDelivered() {
        let body = bytes(#"{"label":"hello"}"#)
        let msg = http("POST /greed/v1/mark HTTP/1.1", "Host: localhost", "X-Greed: 1", "Content-Length: \(body.count)") + body
        expectConsistent(msg, kind: .control(method: "POST", target: "/greed/v1/mark", body: body), client: [])
        expectPrefixesWait(msg)
    }

    @Test func oversizedBodyIs413() {
        let msg = http("PUT /greed/v1/config HTTP/1.1", "Content-Length: \(Wire.Limits.controlBodyCap + 1)")
        expectConsistent(msg, kind: .reject(.httpBodyTooLarge), client: status(413))
    }

    @Test func chunkedAndConflictingLengthsAre400() {
        expectConsistent(http("POST /greed/v1/mark HTTP/1.1", "Transfer-Encoding: chunked"), kind: .reject(.httpBodyFraming), client: status(400))
        expectConsistent(http("POST /greed/v1/mark HTTP/1.1", "Content-Length: 1", "Content-Length: 2"), kind: .reject(.httpBodyFraming), client: status(400))
        expectConsistent(http("POST /greed/v1/mark HTTP/1.1", "Content-Length: -1"), kind: .reject(.httpBodyFraming), client: status(400))
    }

    @Test func otherOriginFormPathsAre404() {
        for path in ["/", "/status", "/greed/v2/status", "/greed/v1", "/index.html"] {
            expectConsistent(http("GET \(path) HTTP/1.1", "Host: 127.0.0.1"), kind: .reject(.httpNotFound), client: status(404))
        }
    }

    @Test func unknownRouteUnderThePrefixStillReachesTheRouter() {
        let msg = http("GET /greed/v1/nope HTTP/1.1")
        expectConsistent(msg, kind: .control(method: "GET", target: "/greed/v1/nope", body: []), client: [])
    }

    @Test func malformedHeadsAreRejectedExactly() {
        let cases: [([UInt8], HTTPParseError, Int)] = [
            (bytes("GET / HTTP/1.1\nHost: x\n\n"), .bareLineFeed, 400),
            (bytes("GET / HTTP/1.1\r\nHost: x\r\n y\r\n\r\n"), .obsoleteLineFolding, 400),
            (bytes("GET / HTTP/1.1\r\nBad Header: x\r\n\r\n"), .malformedHeader, 400),
            (bytes("GET / HTTP/1.1\r\nNoColon\r\n\r\n"), .malformedHeader, 400),
            (bytes("GET / HTTP/1.1\r\n: empty-name\r\n\r\n"), .malformedHeader, 400),
            (bytes("GET / HTTP/1.1\r\nX: a\u{01}b\r\n\r\n"), .malformedHeader, 400),
            (bytes("GET /\r\n\r\n"), .malformedRequestLine, 400),
            (bytes("GET  / HTTP/1.1\r\n\r\n"), .malformedRequestLine, 400),
            (bytes("GET / HTTP/1.1 extra\r\n\r\n"), .malformedRequestLine, 400),
            (bytes("GET / HTTX/1.1\r\n\r\n"), .malformedRequestLine, 400),
            (bytes("GET / HTTP/2.0\r\n\r\n"), .unsupportedVersion, 400),
            (bytes("G@T / HTTP/1.1\r\n\r\n"), .malformedRequestLine, 400),
        ]
        for (msg, error, code) in cases {
            let run = feed(msg.map { [$0] })
            #expect(run.kind == .reject(.httpMalformed(error)), "\(String(decoding: msg, as: UTF8.self).debugDescription)")
            #expect(run.clientBytes == status(code))
            #expect(feed([msg]) == run)
        }
    }

    @Test func tooManyHeadersIs431() {
        let lines = ["GET http://a.test/ HTTP/1.1"] + (0...Wire.Limits.maxHeaderCount).map { "X-H\($0): v" }
        let msg = bytes(lines.joined(separator: "\r\n") + "\r\n\r\n")
        let run = feed([msg])
        #expect(run.kind == .reject(.httpMalformed(.tooManyHeaders)))
        #expect(run.clientBytes == status(431))
        #expect(feed(msg.map { [$0] }) == run)
    }

    @Test func exactlyTheHeaderLimitIsFine() {
        let lines = ["GET http://a.test/ HTTP/1.1"] + (0..<Wire.Limits.maxHeaderCount).map { "X-H\($0): v" }
        let run = feed([bytes(lines.joined(separator: "\r\n") + "\r\n\r\n")])
        guard case .proxy = run.kind else { Issue.record("expected proxy, got \(run.kind)"); return }
    }

    @Test func oversizedHeadIs431WhetherOrNotItEverTerminates() {
        let big = bytes("GET http://a.test/ HTTP/1.1\r\nX-Big: " + String(repeating: "a", count: Wire.Limits.handshakeBufferCap))
        for msg in [big, big + bytes("\r\n\r\n")] {
            let run = feed(msg.map { [$0] })
            #expect(run.kind == .reject(.httpMalformed(.headTooLarge)))
            #expect(run.clientBytes == status(431))
            #expect(feed([msg]).kind == .reject(.httpMalformed(.headTooLarge)))
        }
    }

    @Test func nonProtocolFirstBytesCloseSilently() {
        for first in [UInt8(0x16), 0x00, 0x03, 0x61, 0x7F, 0xFF, 0x40, 0x5B] {
            let run = feed([[first, 0x03, 0x01]])
            #expect(run.kind == .reject(.unrecognizedProtocol), "first byte \(first)")
            #expect(run.clientBytes.isEmpty)
        }
    }

    @Test func partialInputIsNeverDecided() {
        #expect(feed([]).kind == .needMore)
        #expect(feed([bytes("GET http://a.test/ HTTP/1.1\r\nHost: a")]).kind == .needMore)
        #expect(feed([bytes("GET http://a.test/ HTTP/1.1\r\n\r")]).kind == .needMore)
    }

    @Test func randomBuffersNeverTrapOrOverrunLimits() {
        var rng = SeededGenerator(state: 0xC0FFEE)
        let starts: [[UInt8]] = [[], [0x05], [0x04], bytes("GET "), bytes("CONNECT "), bytes("POST /greed/v1/")]
        for _ in 0..<10_000 {
            let length = Int.random(in: 0...80, using: &rng)
            let start = starts[Int.random(in: 0..<starts.count, using: &rng)]
            let junk = (0..<length).map { _ in UInt8.random(in: 0...255, using: &rng) }
            var m = HandshakeMachine()
            let all = start + junk
            var i = 0
            while i < all.count {
                let n = Int.random(in: 1...7, using: &rng)
                _ = m.receive(all[i..<min(all.count, i + n)])
                i += n
            }
            #expect(m.bufferedByteCount <= Wire.Limits.handshakeBufferCap + Wire.Limits.controlBodyCap)
        }
    }

    @Test func randomChunkingsAgreeWithTheMergedRead() {
        var rng = SeededGenerator(state: 42)
        let fixtures: [[UInt8]] = [
            [0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x03, 0x0B] + bytes("example.com") + [0x01, 0xBB],
            [0x04, 0x01, 0x00, 0x50, 0, 0, 0, 1, 0x00] + bytes("example.com") + [0x00],
            http("CONNECT example.com:443 HTTP/1.1", "Host: example.com:443"),
            http("GET http://example.com/x HTTP/1.1", "Connection: close", "X-A: b"),
            http("GET /greed/v1/status HTTP/1.1", "Host: localhost", "X-Greed: 1"),
        ]
        for fixture in fixtures {
            let reference = feed([fixture])
            for _ in 0..<200 {
                var chunks: [[UInt8]] = []
                var i = 0
                while i < fixture.count {
                    let n = Int.random(in: 1...9, using: &rng)
                    chunks.append(Array(fixture[i..<min(fixture.count, i + n)]))
                    i += n
                }
                #expect(feed(chunks) == reference)
            }
        }
    }
}
