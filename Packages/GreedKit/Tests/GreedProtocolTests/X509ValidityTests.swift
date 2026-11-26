import Foundation
import GreedSupport
import GreedTestSupport
import Testing

/// A small fixed-seed generator, so a failure can be replayed.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private func tlv(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
    var out = [tag]
    if body.count < 0x80 {
        out.append(UInt8(body.count))
    } else {
        out += [0x82, UInt8(body.count >> 8), UInt8(body.count & 0xFF)]
    }
    return out + body
}

private func time(_ tag: UInt8, _ text: String) -> [UInt8] { tlv(tag, Array(text.utf8)) }

/// A structurally valid certificate with the given validity elements and no real key or signature.
private func certificate(version: Bool = true, notBefore: [UInt8], notAfter: [UInt8]) -> Data {
    var tbs: [UInt8] = []
    if version { tbs += tlv(0xA0, tlv(0x02, [2])) }
    tbs += tlv(0x02, [1, 2, 3])
    tbs += tlv(0x30, tlv(0x06, [0x2A, 0x03]))
    tbs += tlv(0x30, tlv(0x31, tlv(0x30, tlv(0x06, [0x55, 0x04, 0x03]) + tlv(0x0C, Array("x".utf8)))))
    tbs += tlv(0x30, notBefore + notAfter)
    tbs += tlv(0x30, [])
    return Data(tlv(0x30, tlv(0x30, tbs) + tlv(0x30, tlv(0x06, [0x2A, 0x03])) + tlv(0x03, [0, 1, 2])))
}

private func date(_ unix: TimeInterval) -> Date { Date(timeIntervalSince1970: unix) }

@Suite("X.509 validity reader")
struct X509ValidityTests {
    private func opensslDate(_ text: String) throws -> Date {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "MMM d HH:mm:ss yyyy 'GMT'"
        return try #require(f.date(from: text))
    }

    @Test func aUTCTimeCertificateIsReadAndMatchesWhatOpensslPrinted() throws {
        let sample = TestCertificates.utcTime
        let period = try #require(X509Validity.period(ofDER: sample.der))
        #expect(period.notAfter == (try opensslDate(sample.opensslEndDate)))
        #expect(period.notAfter == date(sample.notAfter))
        #expect(period.notBefore == date(sample.notBefore))
    }

    @Test func aGeneralizedTimeCertificateIsReadAndMatchesWhatOpensslPrinted() throws {
        let sample = TestCertificates.generalizedTime
        let period = try #require(X509Validity.period(ofDER: sample.der))
        #expect(period.notAfter == (try opensslDate(sample.opensslEndDate)))
        #expect(period.notAfter == date(sample.notAfter))
        // notBefore is a UTCTime in the same certificate.
        #expect(period.notBefore == date(sample.notBefore))
    }

    @Test func theTwoSamplesUseTheTwoEncodings() {
        func has(_ needle: [UInt8], _ data: Data) -> Bool { data.range(of: Data(needle)) != nil }
        // Tag, then the length of "YYMMDDHHMMSSZ" (13) or "YYYYMMDDHHMMSSZ" (15).
        #expect(has([0x17, 0x0D], TestCertificates.utcTime.der) && !has([0x18, 0x0F], TestCertificates.utcTime.der))
        #expect(has([0x17, 0x0D], TestCertificates.generalizedTime.der) && has([0x18, 0x0F], TestCertificates.generalizedTime.der))
    }

    @Test func aV1CertificateWithoutTheVersionFieldIsRead() throws {
        let der = certificate(version: false, notBefore: time(0x17, "300101000000Z"), notAfter: time(0x17, "310101000000Z"))
        let period = try #require(X509Validity.period(ofDER: der))
        #expect(period.notBefore == date(1_893_456_000))
        #expect(period.notAfter == date(1_924_992_000))
    }

    @Test func theUTCTimeYearPivotIsFifty() throws {
        func year(_ yy: String) throws -> Date {
            let der = certificate(notBefore: time(0x17, "300101000000Z"), notAfter: time(0x17, "\(yy)0101000000Z"))
            return try #require(X509Validity.period(ofDER: der)).notAfter
        }
        #expect(try year("49") == date(2_493_072_000))  // 2049-01-01
        #expect(try year("50") == date(-631_152_000))  // 1950-01-01
        #expect(try year("99") == date(915_148_800))  // 1999-01-01
        #expect(try year("00") == date(946_684_800))  // 2000-01-01
    }

    @Test func leapDaysAndTheEndOfTheYearAreExact() throws {
        let der = certificate(notBefore: time(0x18, "20240229235959Z"), notAfter: time(0x18, "21001231235959Z"))
        let period = try #require(X509Validity.period(ofDER: der))
        #expect(period.notBefore == date(1_709_251_199))
        #expect(period.notAfter == date(4_133_980_799))
        // 2100 is not a leap year.
        let bad = certificate(notBefore: time(0x18, "20240101000000Z"), notAfter: time(0x18, "21000229000000Z"))
        #expect(X509Validity.period(ofDER: bad) == nil)
    }

    @Test func malformedTimesAreRefused() {
        let good = time(0x17, "300101000000Z")
        for bad in [
            time(0x17, "3001010000Z"),  // no seconds
            time(0x17, "300101000000+0100"),  // an offset instead of Z
            time(0x17, "301301000000Z"),  // month 13
            time(0x17, "300001000000Z"),  // month 0
            time(0x17, "300132000000Z"),  // day 32
            time(0x17, "300101240000Z"),  // hour 24
            time(0x17, "300101006000Z"),  // minute 60
            time(0x17, "300101000099Z"),  // second 99
            time(0x17, "30010100000AZ"),  // not a digit
            time(0x18, "20300101000000.5Z"),  // fractional seconds
            time(0x18, "300101000000Z"),  // UTCTime text in a GeneralizedTime
            time(0x13, "300101000000Z"),  // a PrintableString
            time(0x17, ""),
        ] {
            #expect(X509Validity.period(ofDER: certificate(notBefore: good, notAfter: bad)) == nil)
            #expect(X509Validity.period(ofDER: certificate(notBefore: bad, notAfter: good)) == nil)
        }
    }

    @Test func indefiniteLengthsLongLengthFieldsAndOverlongLengthsAreRefused() throws {
        let valid = Array(TestCertificates.utcTime.der)
        // The outer SEQUENCE becomes indefinite length.
        var indefinite = valid
        indefinite.replaceSubrange(1..<3, with: [0x80])
        #expect(X509Validity.period(ofDER: Data(indefinite)) == nil)
        // A five-byte length field.
        var five = valid
        five.replaceSubrange(1..<3, with: [0x85, 0, 0, 0, 1, 0x2F])
        #expect(X509Validity.period(ofDER: Data(five)) == nil)
        // A length beyond the bytes that remain.
        var long = valid
        long[2] = 0xFF
        #expect(X509Validity.period(ofDER: Data(long)) == nil)
        // The longest legal field (four bytes) with a huge value.
        let huge: [UInt8] = [0x30, 0x84, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]
        #expect(X509Validity.period(ofDER: Data(huge)) == nil)
        // A long-form tag.
        #expect(X509Validity.period(ofDER: Data([0x3F, 0x81, 0x00, 0x00])) == nil)
        // Wrong outer tag.
        var wrong = valid
        wrong[0] = 0x31
        #expect(X509Validity.period(ofDER: Data(wrong)) == nil)
    }

    @Test func emptyAndTinyInputsGiveNil() {
        #expect(X509Validity.period(ofDER: Data()) == nil)
        for byte in UInt8.min...UInt8.max { #expect(X509Validity.period(ofDER: Data([byte])) == nil) }
        #expect(X509Validity.period(ofDER: Data([0x30, 0x00])) == nil)
        #expect(X509Validity.period(ofDER: Data([0x30, 0x02, 0x30, 0x00])) == nil)
    }

    @Test func everyTruncationOfAValidCertificateReturnsWithoutCrashing() {
        for sample in [TestCertificates.utcTime, TestCertificates.generalizedTime] {
            for length in 0..<sample.der.count {
                // Only the full certificate is complete, but a prefix may still happen to parse: that is fine. It must not trap.
                _ = X509Validity.period(ofDER: sample.der.prefix(length))
            }
            #expect(X509Validity.period(ofDER: sample.der) != nil)
        }
        // A prefix that cuts the outer SEQUENCE short is refused, because its length no longer fits.
        #expect(X509Validity.period(ofDER: TestCertificates.utcTime.der.prefix(100)) == nil)
    }

    @Test func aFewThousandSingleByteCorruptionsReturnWithoutCrashing() {
        var generator = SplitMix64(state: 0x6772_6565_6421)
        var parsed = 0
        for sample in [TestCertificates.utcTime, TestCertificates.generalizedTime] {
            for _ in 0..<2500 {
                var bytes = sample.der
                let index = Int.random(in: 0..<bytes.count, using: &generator)
                bytes[bytes.startIndex + index] = UInt8.random(in: 0...255, using: &generator)
                if X509Validity.period(ofDER: bytes) != nil { parsed += 1 }
            }
        }
        // Most corruptions hit signature or key bytes and leave the validity readable; the point is that none trap.
        #expect(parsed > 1000)
    }

    @Test func corruptionAtEveryOffsetAndInEverySubsliceIsSafe() {
        let der = TestCertificates.generalizedTime.der
        for offset in 0..<der.count {
            for value: UInt8 in [0x00, 0x7F, 0x80, 0x81, 0x84, 0xFF] {
                var bytes = der
                bytes[bytes.startIndex + offset] = value
                _ = X509Validity.period(ofDER: bytes)
            }
        }
        // A Data slice does not start at index 0.
        let padded = Data([9, 9, 9]) + der
        #expect(X509Validity.period(ofDER: padded.dropFirst(3)) != nil)
    }
}
