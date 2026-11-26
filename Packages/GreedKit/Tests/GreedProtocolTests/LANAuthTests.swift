import Foundation
import GreedProtocol
import Testing

@Suite("LAN challenge-response")
struct LANAuthTests {
    static let token = AuthToken(bytes: (0..<32).map { UInt8($0) })!
    static let nonce: [UInt8] = (1...16).map { UInt8($0) }
    static let instance = "inst-1"

    @Test func knownAnswerVector() {
        // HMAC-SHA256(key = 00..1f, msg = 01..10 || "inst-1" || "greed-v1"), computed independently with Python's hmac module.
        let expected = hex("88db514e095ed1379f2aa17818e92cbbdc297427b5b67a53a261334e818fe572")
        let got = LANAuth.response(token: Self.token, nonce: Self.nonce, instanceID: Self.instance)
        #expect(got == expected)
    }

    @Test func challengeLayout() {
        #expect(Wire.Auth.magic == [0xA7, 0x47, 0x52, 0x44, 0x01])
        let server = LANAuthServer(token: Self.token, instanceID: Self.instance, nonce: Self.nonce)
        #expect(server.challengeBytes == Wire.Auth.magic + Self.nonce)
        #expect(server.challengeBytes.count == 21)
        #expect(LANAuth.makeNonce().count == 16)
        #expect(LANAuth.makeNonce() != LANAuth.makeNonce())
    }

    @Test func successWholeAndByteByByte() {
        let good = LANAuth.response(token: Self.token, nonce: Self.nonce, instanceID: Self.instance)
        var whole = LANAuthServer(token: Self.token, instanceID: Self.instance, nonce: Self.nonce)
        #expect(whole.receive(good) == .authenticated(residual: []))

        var single = LANAuthServer(token: Self.token, instanceID: Self.instance, nonce: Self.nonce)
        for (i, byte) in good.enumerated() {
            let outcome = single.receive([byte])
            if i < good.count - 1 { #expect(outcome == .needMore) } else { #expect(outcome == .authenticated(residual: [])) }
        }
    }

    @Test func proxyBytesAfterTheResponseAreSurfaced() {
        let good = LANAuth.response(token: Self.token, nonce: Self.nonce, instanceID: Self.instance)
        let payload: [UInt8] = [0x05, 0x01, 0x00]
        var server = LANAuthServer(token: Self.token, instanceID: Self.instance, nonce: Self.nonce)
        #expect(server.receive(good + payload) == .authenticated(residual: payload))
        for split in 1..<(good.count + payload.count) {
            var s = LANAuthServer(token: Self.token, instanceID: Self.instance, nonce: Self.nonce)
            let all = good + payload
            let first = s.receive(all[..<split])
            if split < good.count {
                #expect(first == .needMore)
                #expect(s.receive(all[split...]) == .authenticated(residual: payload))
            } else {
                #expect(first == .authenticated(residual: Array(all[good.count..<split])))
            }
        }
    }

    @Test func wrongTokenWrongInstanceAndGarbageFail() {
        let other = AuthToken.generate()
        let bad = LANAuth.response(token: other, nonce: Self.nonce, instanceID: Self.instance)
        var a = LANAuthServer(token: Self.token, instanceID: Self.instance, nonce: Self.nonce)
        #expect(a.receive(bad) == .failed)

        let wrongInstance = LANAuth.response(token: Self.token, nonce: Self.nonce, instanceID: "inst-2")
        var b = LANAuthServer(token: Self.token, instanceID: Self.instance, nonce: Self.nonce)
        #expect(b.receive(wrongInstance) == .failed)

        var c = LANAuthServer(token: Self.token, instanceID: Self.instance, nonce: Self.nonce)
        #expect(c.receive([UInt8](repeating: 0, count: 32)) == .failed)
        #expect(c.receive([1]) == .failed, "a failed exchange stays failed")

        var flipped = LANAuth.response(token: Self.token, nonce: Self.nonce, instanceID: Self.instance)
        flipped[31] ^= 0x01
        var d = LANAuthServer(token: Self.token, instanceID: Self.instance, nonce: Self.nonce)
        #expect(d.receive(flipped) == .failed)
    }

    @Test func aCapturedResponseIsUselessOnAnotherConnection() {
        var first = LANAuthServer(token: Self.token, instanceID: Self.instance)
        let captured = LANAuth.response(token: Self.token, nonce: first.nonce, instanceID: Self.instance)
        #expect(first.receive(captured) == .authenticated(residual: []))

        var replay = LANAuthServer(token: Self.token, instanceID: Self.instance)
        #expect(replay.nonce != first.nonce)
        #expect(replay.receive(captured) == .failed)
    }

    @Test func verifyRejectsWrongLengths() {
        let good = LANAuth.response(token: Self.token, nonce: Self.nonce, instanceID: Self.instance)
        #expect(LANAuth.verify(response: good, token: Self.token, nonce: Self.nonce, instanceID: Self.instance))
        #expect(!LANAuth.verify(response: Array(good.dropLast()), token: Self.token, nonce: Self.nonce, instanceID: Self.instance))
        #expect(!LANAuth.verify(response: good + [0], token: Self.token, nonce: Self.nonce, instanceID: Self.instance))
        #expect(!LANAuth.verify(response: [], token: Self.token, nonce: Self.nonce, instanceID: Self.instance))
    }

    @Test func tokenGenerationEncodingAndRedaction() {
        let t = AuthToken.generate()
        #expect(t.bytes.count == 32)
        #expect(t != AuthToken.generate())
        #expect(AuthToken(base64URL: t.base64URL) == t)
        #expect(!t.base64URL.contains("=") && !t.base64URL.contains("+") && !t.base64URL.contains("/"))
        #expect(t.base64URL.count == 43)
        #expect(AuthToken(base64URL: "short") == nil)
        #expect(AuthToken(bytes: [1, 2, 3]) == nil)
        #expect(!"\(t)".contains(t.base64URL))
        #expect(!String(reflecting: t).contains(t.base64URL))
    }
}
