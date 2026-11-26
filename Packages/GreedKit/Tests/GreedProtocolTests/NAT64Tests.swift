import Foundation
import GreedProtocol
import Testing

@Suite("RFC 6052 and RFC 7050")
struct NAT64Tests {
    static let v4 = IPv4Address(192, 0, 2, 33)

    /// RFC 6052 section 2.4: examples of 192.0.2.33 embedded in 2001:db8::/32 and the longer prefixes derived from it.
    static let rfc6052: [(prefix: String, length: Int, expected: String)] = [
        ("2001:db8::", 32, "2001:db8:c000:221::"),
        ("2001:db8:100::", 40, "2001:db8:1c0:2:21::"),
        ("2001:db8:122::", 48, "2001:db8:122:c000:2:2100::"),
        ("2001:db8:122:300::", 56, "2001:db8:122:3c0:0:221::"),
        ("2001:db8:122:344::", 64, "2001:db8:122:344:c0:2:2100::"),
        ("2001:db8:122:344::", 96, "2001:db8:122:344::c000:221"),
    ]

    @Test(arguments: rfc6052)
    func synthesisMatchesTheRFC(prefix: String, length: Int, expected: String) {
        let p = NAT64Prefix(IPv6Address(string: prefix)!, length: length)!
        let out = p.synthesize(Self.v4)
        #expect(out == IPv6Address(string: expected)!, "/\(length): got \(out)")
        #expect(p.extract(from: out) == Self.v4)
        #expect(out.bytes[8] == 0, "the u octet stays zero")
    }

    @Test func wellKnownPrefix() {
        let p = NAT64Prefix.wellKnown
        #expect(p.length == 96)
        #expect(p.prefix == IPv6Address(string: "64:ff9b::")!)
        #expect(p.synthesize(Self.v4) == IPv6Address(string: "64:ff9b::192.0.2.33")!)
        #expect(p.synthesize(Self.v4).description == "64:ff9b::c000:221")
    }

    @Test func roundTripAllLengthsAndManyAddresses() {
        var rng = SeededGenerator(state: 7)
        for length in NAT64Prefix.validLengths {
            let prefix = NAT64Prefix(IPv6Address(string: "2600:abcd:ef01:2345:0:1234::")!, length: length)!
            for _ in 0..<200 {
                let v4 = IPv4Address(UInt32.random(in: 0...UInt32.max, using: &rng))
                let synthesized = prefix.synthesize(v4)
                #expect(prefix.extract(from: synthesized) == v4)
                #expect(synthesized.bytes[8] == 0)
            }
        }
    }

    @Test func extractionRejectsForeignAndMalformedAddresses() {
        let p = NAT64Prefix(IPv6Address(string: "2001:db8:122::")!, length: 48)!
        #expect(p.extract(from: IPv6Address(string: "2001:db8:123:c000:2:2100::")!) == nil, "different prefix")
        #expect(p.extract(from: IPv6Address(string: "2001:db8:122:c000:2:2100:0:1")!) == nil, "non-zero suffix")
        #expect(p.extract(from: IPv6Address(string: "2001:db8:122:c000:102:2100::")!) == nil, "non-zero u octet")
        #expect(p.extract(from: p.synthesize(Self.v4)) == Self.v4)
    }

    @Test func invalidLengthsAreRefusedAndBitsPastTheLengthAreCleared() {
        for bad in [0, 8, 24, 33, 63, 65, 95, 97, 128] {
            #expect(NAT64Prefix(IPv6Address(string: "2001:db8::")!, length: bad) == nil, "/\(bad)")
        }
        #expect(NAT64Prefix(IPv6Address(string: "2001:db8:1:2:ff00::")!, length: 96) == nil, "u octet must be zero")
        let p = NAT64Prefix(IPv6Address(string: "2001:db8:ffff:ffff:ffff:ffff:ffff:ffff")!, length: 32)!
        #expect(p.prefix == IPv6Address(string: "2001:db8::")!)
    }

    @Test(arguments: NAT64Prefix.validLengths)
    func inferenceFindsEveryPrefixLength(length: Int) {
        let prefix = NAT64Prefix(IPv6Address(string: "2600:1234:5678:9abc::")!, length: length)!
        let answers = NAT64Discovery.wellKnownIPv4.map { prefix.synthesize($0) }
        #expect(NAT64Discovery.infer(fromAAAA: answers) == prefix)
        #expect(NAT64Discovery.infer(fromAAAA: [answers[0]]) == prefix)
        #expect(NAT64Discovery.infer(fromAAAA: [answers[1]]) == prefix)
        #expect(NAT64Discovery.infer(fromAAAA: answers.reversed()) == prefix)
    }

    @Test func inferenceOnRealisticAnswers() {
        #expect(NAT64Discovery.infer(fromAAAAText: ["64:ff9b::c000:aa", "64:ff9b::c000:ab"]) == .wellKnown)
        let carrier = NAT64Discovery.infer(fromAAAAText: ["2600:1000:b00c:aaaa:0:0:c000:aa"])
        #expect(carrier == NAT64Prefix(IPv6Address(string: "2600:1000:b00c:aaaa::")!, length: 96))
    }

    @Test func inferenceRejectsUnrelatedAnswers() {
        #expect(NAT64Discovery.infer(fromAAAA: []) == nil)
        #expect(NAT64Discovery.infer(fromAAAAText: ["2606:4700::1111", "::1", "64:ff9b::808:808"]) == nil)
        #expect(NAT64Discovery.infer(fromAAAAText: ["not an address"]) == nil)
    }

    @Test func inferencePrefersAgreementOverASingleStray() {
        let a = NAT64Prefix(IPv6Address(string: "2600:1::")!, length: 96)!
        let b = NAT64Prefix(IPv6Address(string: "2600:2::")!, length: 96)!
        let answers = [a.synthesize(NAT64Discovery.wellKnownIPv4[0]), b.synthesize(NAT64Discovery.wellKnownIPv4[0]), b.synthesize(NAT64Discovery.wellKnownIPv4[1])]
        #expect(NAT64Discovery.infer(fromAAAA: answers) == b)
    }

    @Test func wellKnownNames() {
        #expect(NAT64Discovery.hostName == "ipv4only.arpa")
        #expect(NAT64Discovery.wellKnownIPv4.map(\.description) == ["192.0.0.170", "192.0.0.171"])
    }
}
