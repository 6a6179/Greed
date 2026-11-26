import Foundation
import GreedProtocol
import Testing

@Suite("SOCKS5 handshake")
struct SOCKS5HandshakeTests {
    static let greeting: [UInt8] = [0x05, 0x01, 0x00]
    static let methodOK: [UInt8] = [0x05, 0x00]

    static func connectDomain(_ name: String, port: UInt16) -> [UInt8] {
        [0x05, 0x01, 0x00, 0x03, UInt8(name.utf8.count)] + bytes(name) + [UInt8(port >> 8), UInt8(port & 0xff)]
    }

    @Test func connectWithDomain() {
        let msg = Self.greeting + Self.connectDomain("example.com", port: 443)
        expectConsistent(msg, kind: .proxy(.socks5, target("example.com", 443), upstreamHead: []), client: Self.methodOK)
    }

    @Test func connectWithIPv4() {
        let msg = Self.greeting + [0x05, 0x01, 0x00, 0x01, 93, 184, 216, 34, 0x00, 0x50]
        expectConsistent(msg, kind: .proxy(.socks5, target("93.184.216.34", 80), upstreamHead: []), client: Self.methodOK)
    }

    @Test func connectWithIPv6() {
        let addr = hex("2606 4700 0000 0000 0000 0000 0000 1111")
        let msg = Self.greeting + [0x05, 0x01, 0x00, 0x04] + addr + [0x01, 0xBB]
        expectConsistent(msg, kind: .proxy(.socks5, target("2606:4700::1111", 443), upstreamHead: []), client: Self.methodOK)
    }

    @Test func multipleMethodsIncludingNoAuthAreAccepted() {
        let msg: [UInt8] = [0x05, 0x03, 0x02, 0x00, 0x01] + Self.connectDomain("a.test", port: 1)
        expectConsistent(msg, kind: .proxy(.socks5, target("a.test", 1), upstreamHead: []), client: Self.methodOK)
    }

    @Test func domainThatIsAnIPLiteralBecomesALiteral() {
        let msg = Self.greeting + Self.connectDomain("10.1.2.3", port: 80)
        expectConsistent(msg, kind: .proxy(.socks5, target("10.1.2.3", 80), upstreamHead: []), client: Self.methodOK)
    }

    @Test func greetingAloneAsksForMoreAfterReplying() {
        var m = HandshakeMachine()
        #expect(m.receive(Self.greeting) == .sendAndContinue(Self.methodOK))
        #expect(m.receive([UInt8]()) == .needMore)
        let reply = m.receive(Self.connectDomain("x.test", port: 9))
        guard case .proxy(let req) = reply else { Issue.record("expected proxy, got \(reply)"); return }
        #expect(req.clientPrefix.isEmpty)
        #expect(req.target == target("x.test", 9))
    }

    @Test func prefixesOfAValidExchangeNeverDecide() {
        expectPrefixesWait(Self.greeting + Self.connectDomain("example.com", port: 443))
    }

    @Test func userPasswordOnlyIsRefused() {
        expectConsistent([0x05, 0x01, 0x02], kind: .reject(.socks5NoAcceptableMethod), client: [0x05, 0xFF])
    }

    @Test func zeroMethodsIsRefused() {
        expectConsistent([0x05, 0x00], kind: .reject(.socks5NoAcceptableMethod), client: [0x05, 0xFF])
    }

    @Test(arguments: [(UInt8(0x02), "BIND"), (0x03, "UDP ASSOCIATE"), (0x05, "hev UDP-in-TCP"), (0x00, "zero"), (0xFF, "ff")])
    func otherCommandsGetRep07(command: UInt8, label: String) {
        // The address is irrelevant: the verdict comes as soon as the command byte is seen.
        let msg = Self.greeting + [0x05, command, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
        let expected = Self.methodOK + Replies.socks5(.commandNotSupported)
        #expect(Replies.socks5(.commandNotSupported) == [0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0], "\(label)")
        expectConsistent(msg, kind: .reject(.socks5UnsupportedCommand), client: expected)
    }

    @Test func unknownAddressTypeGetsRep08() {
        let msg = Self.greeting + [0x05, 0x01, 0x00, 0x09, 1, 2, 3]
        expectConsistent(msg, kind: .reject(.socks5UnsupportedAddressType), client: Self.methodOK + Replies.socks5(.addressTypeNotSupported))
    }

    @Test func emptyDomainPortZeroNulAndBadReservedGetRep01() {
        let general = Self.methodOK + Replies.socks5(.generalFailure)
        expectConsistent(Self.greeting + [0x05, 0x01, 0x00, 0x03, 0x00, 0x00, 0x50], kind: .reject(.socks5Malformed), client: general)
        expectConsistent(Self.greeting + Self.connectDomain("example.com", port: 0), kind: .reject(.invalidTarget), client: general)
        expectConsistent(Self.greeting + [0x05, 0x01, 0x00, 0x01, 1, 2, 3, 4, 0, 0], kind: .reject(.invalidTarget), client: general)
        expectConsistent(Self.greeting + [0x05, 0x01, 0x00, 0x03, 0x03, 0x61, 0x00, 0x62, 0x00, 0x50], kind: .reject(.socks5Malformed), client: general)
        expectConsistent(Self.greeting + [0x05, 0x01, 0x01, 0x01, 1, 2, 3, 4, 0, 80], kind: .reject(.socks5Malformed), client: general)
        expectConsistent(Self.greeting + [0x04, 0x01, 0x00, 0x01, 1, 2, 3, 4, 0, 80], kind: .reject(.socks5Malformed), client: general)
        // invalid UTF-8
        expectConsistent(Self.greeting + [0x05, 0x01, 0x00, 0x03, 0x02, 0xC3, 0x28, 0x00, 0x50], kind: .reject(.socks5Malformed), client: general)
    }

    @Test func numericLookingDomainsAreNotAllowed() {
        let denied = Self.methodOK + Replies.socks5(.notAllowed)
        for name in ["2130706433", "0x7f.1", "10.1", "0177.0.0.1"] {
            expectConsistent(Self.greeting + Self.connectDomain(name, port: 80), kind: .reject(.ambiguousTarget), client: denied)
        }
    }

    @Test func pipelinedGreetingAndRequestKeepTheMethodReplyInOrder() {
        let run = feed([Self.greeting + Self.connectDomain("example.com", port: 443) + bytes("early")])
        #expect(run.clientBytes == Self.methodOK)
        #expect(run.payload == bytes("early"))
    }

    @Test func finishedMachineIgnoresFurtherInput() {
        var m = HandshakeMachine()
        _ = m.receive([0x16, 0x03, 0x01])
        #expect(m.isFinished)
        #expect(m.receive(bytes("GET / HTTP/1.1\r\n\r\n")) == .needMore)
    }
}

@Suite("SOCKS4 and SOCKS4a handshake")
struct SOCKS4HandshakeTests {
    static func v4(port: UInt16, ip: [UInt8], user: String = "") -> [UInt8] {
        [0x04, 0x01, UInt8(port >> 8), UInt8(port & 0xff)] + ip + bytes(user) + [0x00]
    }

    @Test func socks4Connect() {
        let msg = Self.v4(port: 443, ip: [93, 184, 216, 34], user: "user")
        expectConsistent(msg, kind: .proxy(.socks4, target("93.184.216.34", 443), upstreamHead: []), client: [])
        expectPrefixesWait(msg)
    }

    @Test func socks4aConnectWithHostname() {
        let msg = Self.v4(port: 80, ip: [0, 0, 0, 1]) + bytes("example.com") + [0x00]
        expectConsistent(msg, kind: .proxy(.socks4, target("example.com", 80), upstreamHead: []), client: [])
        expectPrefixesWait(msg)
    }

    @Test func socks4aWithUserIDAndHostname() {
        let msg = Self.v4(port: 8080, ip: [0, 0, 0, 255], user: "bob") + bytes("a.b.test") + [0x00]
        expectConsistent(msg, kind: .proxy(.socks4, target("a.b.test", 8080), upstreamHead: []), client: [])
    }

    @Test func zeroAddressWithoutFourthOctetIsAPlainLiteral() {
        let msg = Self.v4(port: 80, ip: [0, 0, 0, 0])
        expectConsistent(msg, kind: .proxy(.socks4, target("0.0.0.0", 80), upstreamHead: []), client: [])
    }

    @Test func bindAndPortZeroAreRejected() {
        let rejected = Replies.socks4(.rejected)
        #expect(rejected == [0x00, 0x5B, 0, 0, 0, 0, 0, 0])
        expectConsistent([0x04, 0x02, 0x00, 0x50, 1, 2, 3, 4, 0x00], kind: .reject(.socks4UnsupportedCommand), client: rejected)
        expectConsistent(Self.v4(port: 0, ip: [1, 2, 3, 4]), kind: .reject(.invalidTarget), client: rejected)
    }

    @Test func overLongUserIDIsRejected() {
        let long = String(repeating: "u", count: 300)
        let msg = [UInt8]([0x04, 0x01, 0x00, 0x50, 1, 2, 3, 4]) + bytes(long) + [0x00]
        let run = feed(msg.map { [$0] })
        #expect(run.kind == .reject(.socks4Malformed))
        #expect(run.clientBytes == Replies.socks4(.rejected))
        #expect(feed([msg]).kind == .reject(.socks4Malformed))
    }

    @Test func userIDOfExactlyTheLimitIsAccepted() {
        let user = String(repeating: "u", count: Wire.Limits.socks4FieldCap)
        let msg = Self.v4(port: 80, ip: [1, 2, 3, 4], user: user)
        expectConsistent(msg, kind: .proxy(.socks4, target("1.2.3.4", 80), upstreamHead: []), client: [])
    }

    @Test func overLongHostnameIsRejected() {
        let name = String(repeating: "a", count: 300)
        let msg = Self.v4(port: 80, ip: [0, 0, 0, 1]) + bytes(name) + [0x00]
        #expect(feed([msg]).kind == .reject(.socks4Malformed))
        #expect(feed(msg.map { [$0] }).kind == .reject(.socks4Malformed))
    }

    @Test func numericHostnameIsRefused() {
        let msg = Self.v4(port: 80, ip: [0, 0, 0, 1]) + bytes("2130706433") + [0x00]
        expectConsistent(msg, kind: .reject(.ambiguousTarget), client: Replies.socks4(.rejected))
    }
}
