import Foundation
import GreedProtocol
import Testing

@Suite("Reply builders")
struct RepliesTests {
    @Test(arguments: [
        (Socks5Reply.succeeded, UInt8(0x00)), (.generalFailure, 0x01), (.notAllowed, 0x02), (.networkUnreachable, 0x03),
        (.hostUnreachable, 0x04), (.connectionRefused, 0x05), (.ttlExpired, 0x06), (.commandNotSupported, 0x07),
        (.addressTypeNotSupported, 0x08),
    ])
    func socks5EveryRepCode(rep: Socks5Reply, code: UInt8) {
        #expect(rep.rawValue == code)
        #expect(Replies.socks5(rep) == [0x05, code, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
    }

    @Test func socks5BoundAddressForms() {
        #expect(Replies.socks5(.succeeded, bound: .v4(IPv4Address(10, 1, 2, 3)), port: 0x1F90) == [0x05, 0x00, 0x00, 0x01, 10, 1, 2, 3, 0x1F, 0x90])
        let v6 = IPAddress(string: "2001:db8::1")!
        #expect(Replies.socks5(.succeeded, bound: v6, port: 443) == [0x05, 0x00, 0x00, 0x04] + v6.bytes + [0x01, 0xBB])
        #expect(Replies.socks5(.succeeded, bound: v6, port: 443).count == 22)
    }

    @Test func socks5MethodSelection() {
        #expect(Replies.socks5NoAuth == [0x05, 0x00])
        #expect(Replies.socks5NoAcceptableMethod == [0x05, 0xFF])
    }

    @Test(arguments: [
        (Socks4Reply.granted, UInt8(0x5A)), (.rejected, 0x5B), (.identdUnreachable, 0x5C), (.identdMismatch, 0x5D),
    ])
    func socks4EveryCode(code: Socks4Reply, byte: UInt8) {
        #expect(Replies.socks4(code) == [0x00, byte, 0, 0, 0, 0, 0, 0])
    }

    @Test func socks4EchoesPortAndAddress() {
        #expect(Replies.socks4(.granted, port: 80, address: IPv4Address(1, 2, 3, 4)) == [0x00, 0x5A, 0x00, 0x50, 1, 2, 3, 4])
    }

    @Test func httpResponsesCarryLengthAndCloseAndNothingElse() {
        #expect(String(decoding: Replies.http(status: 403), as: UTF8.self) == "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        #expect(String(decoding: Replies.http(status: 431), as: UTF8.self).hasPrefix("HTTP/1.1 431 Request Header Fields Too Large\r\n"))
        #expect(String(decoding: Replies.httpConnectEstablished, as: UTF8.self) == "HTTP/1.1 200 Connection Established\r\n\r\n")
        let json = Replies.json(body: bytes("{}"))
        let text = String(decoding: json, as: UTF8.self)
        #expect(text == "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
        #expect(!text.lowercased().contains("access-control"))
    }

    @Test func connectFailureMappingTable() {
        let table: [(ConnectFailure, Socks5Reply, Int)] = [
            (.refused, .connectionRefused, 502),
            (.networkUnreachable, .networkUnreachable, 503),
            (.cellularUnavailable, .networkUnreachable, 503),
            (.hostUnreachable, .hostUnreachable, 502),
            (.timedOut, .hostUnreachable, 504),
            (.dnsFailure, .hostUnreachable, 502),
            (.policyDenied, .notAllowed, 403),
            (.general, .generalFailure, 502),
            (.overCapacity, .generalFailure, 503),
        ]
        for (failure, rep, status) in table {
            #expect(failure.socks5Reply == rep, "\(failure)")
            #expect(failure.httpStatus == status, "\(failure)")
            #expect(Replies.failure(for: .socks5, failure) == Replies.socks5(rep))
            #expect(Replies.failure(for: .httpConnect, failure) == Replies.http(status: status))
            #expect(Replies.failure(for: .httpForward, failure) == Replies.http(status: status))
            #expect(Replies.failure(for: .socks4, failure) == Replies.socks4(.rejected))
        }
    }

    @Test func successByProtocol() {
        #expect(Replies.success(for: .socks5) == [0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
        #expect(Replies.success(for: .socks4) == [0x00, 0x5A, 0, 0, 0, 0, 0, 0])
        #expect(Replies.success(for: .httpConnect) == Replies.httpConnectEstablished)
        #expect(Replies.success(for: .httpForward).isEmpty)
    }
}
