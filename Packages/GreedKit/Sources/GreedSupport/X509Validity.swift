import Foundation

/// Reads the validity period of an X.509 certificate from its DER bytes. iOS has no `SecCertificateCopyValues`, and a
/// re-signed app stops launching when the signing certificate expires, so the app has to read it itself.
///
/// This is a minimal reader for one path through the certificate:
/// `Certificate -> tbsCertificate -> [0] version?, serialNumber, signature, issuer, validity -> notBefore, notAfter`.
/// It never traps: every length is checked against the bytes that remain, indefinite lengths and length fields longer
/// than four bytes are refused, and anything unexpected gives nil.
public enum X509Validity {
    public struct Period: Equatable, Sendable {
        public var notBefore: Date
        public var notAfter: Date
    }

    public static func period(ofDER der: Data) -> Period? {
        let bytes = [UInt8](der)
        var outer = DERCursor(bytes: bytes, position: 0, end: bytes.count)
        guard let certificate = outer.next(), certificate.tag == 0x30 else { return nil }
        var inCertificate = DERCursor(bytes: bytes, position: certificate.body.lowerBound, end: certificate.body.upperBound)
        guard let tbs = inCertificate.next(), tbs.tag == 0x30 else { return nil }
        var fields = DERCursor(bytes: bytes, position: tbs.body.lowerBound, end: tbs.body.upperBound)

        guard var element = fields.next() else { return nil }
        if element.tag == 0xA0 {  // [0] EXPLICIT version, absent in v1 certificates
            guard let next = fields.next() else { return nil }
            element = next
        }
        guard element.tag == 0x02 else { return nil }  // serialNumber
        guard let signature = fields.next(), signature.tag == 0x30 else { return nil }
        guard let issuer = fields.next(), issuer.tag == 0x30 else { return nil }
        guard let validity = fields.next(), validity.tag == 0x30 else { return nil }

        var times = DERCursor(bytes: bytes, position: validity.body.lowerBound, end: validity.body.upperBound)
        guard let start = times.next(), let end = times.next(),
              let notBefore = time(start, in: bytes), let notAfter = time(end, in: bytes)
        else { return nil }
        return Period(notBefore: notBefore, notAfter: notAfter)
    }

    /// UTCTime `YYMMDDHHMMSSZ` (YY below 50 means 20YY) or GeneralizedTime `YYYYMMDDHHMMSSZ`. Nothing else is accepted.
    static func time(_ element: DERElement, in bytes: [UInt8]) -> Date? {
        let text = bytes[element.body]
        let digitCount: Int
        switch element.tag {
        case 0x17: digitCount = 12
        case 0x18: digitCount = 14
        default: return nil
        }
        guard text.count == digitCount + 1, text.last == UInt8(ascii: "Z") else { return nil }
        var digits: [Int] = []
        for byte in text.dropLast() {
            guard byte >= 0x30, byte <= 0x39 else { return nil }
            digits.append(Int(byte) - 0x30)
        }
        func number(_ range: Range<Int>) -> Int { digits[range].reduce(0) { $0 * 10 + $1 } }
        var cursor = 0
        let year: Int
        if element.tag == 0x17 {
            let yy = number(0..<2)
            year = yy < 50 ? 2000 + yy : 1900 + yy
            cursor = 2
        } else {
            year = number(0..<4)
            cursor = 4
        }
        let month = number(cursor..<cursor + 2)
        let day = number(cursor + 2..<cursor + 4)
        let hour = number(cursor + 4..<cursor + 6)
        let minute = number(cursor + 6..<cursor + 8)
        let second = number(cursor + 8..<cursor + 10)
        guard (1...12).contains(month), hour < 24, minute < 60, second < 61 else { return nil }
        guard day >= 1, day <= daysIn(month: month, year: year) else { return nil }
        let days = daysFromCivil(year: year, month: month, day: day)
        return Date(timeIntervalSince1970: Double(days * 86_400 + hour * 3600 + minute * 60 + second))
    }

    private static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    /// Days since 1970-01-01 of a proleptic Gregorian date (Howard Hinnant's algorithm), in plain integer arithmetic.
    private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}

struct DERElement {
    var tag: UInt8
    var body: Range<Int>
}

/// Walks the elements of one constructed value. Only single-byte tags are understood; the long tag form gives nil.
struct DERCursor {
    let bytes: [UInt8]
    var position: Int
    let end: Int

    mutating func next() -> DERElement? {
        guard position >= 0, end <= bytes.count, position + 2 <= end else { return nil }
        let tag = bytes[position]
        guard tag & 0x1F != 0x1F else { return nil }
        let first = bytes[position + 1]
        var cursor = position + 2
        var length = 0
        if first < 0x80 {
            length = Int(first)
        } else {
            let count = Int(first & 0x7F)
            // 0x80 is the indefinite form; more than four length bytes is not a certificate.
            guard count >= 1, count <= 4, cursor + count <= end else { return nil }
            for _ in 0..<count {
                length = length << 8 | Int(bytes[cursor])
                cursor += 1
            }
        }
        guard length <= end - cursor else { return nil }
        let body = cursor..<(cursor + length)
        position = body.upperBound
        return DERElement(tag: tag, body: body)
    }
}
