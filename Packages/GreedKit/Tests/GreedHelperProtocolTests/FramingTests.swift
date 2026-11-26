import Foundation
import Testing

@testable import GreedHelperProtocol

@Suite struct FramingTests {
    private func frame(_ bytes: [UInt8]) throws -> Data { try HelperFraming.encode(Data(bytes)) }

    @Test func lengthPrefixIsBigEndian() throws {
        let data = try HelperFraming.encode(Data(repeating: 0x41, count: 0x0102))
        #expect(Array(data.prefix(4)) == [0, 0, 0x01, 0x02])
        #expect(data.count == 4 + 0x0102)
    }

    @Test func decodesFramesSplitAtEveryByteBoundary() throws {
        let a = try frame([1, 2, 3])
        let b = try frame([9])
        let stream = a + b
        var decoder = FrameDecoder()
        var out: [Data] = []
        for byte in stream {
            decoder.append(Data([byte]))
            while let f = try decoder.next() { out.append(f) }
        }
        #expect(out == [Data([1, 2, 3]), Data([9])])
    }

    @Test func decodesMergedFramesFromOneRead() throws {
        var decoder = FrameDecoder()
        decoder.append(try frame([1]) + frame([2, 2]) + frame([3, 3, 3]))
        #expect(try decoder.next() == Data([1]))
        #expect(try decoder.next() == Data([2, 2]))
        #expect(try decoder.next() == Data([3, 3, 3]))
        #expect(try decoder.next() == nil)
    }

    @Test func exactlyTheLimitIsAccepted() throws {
        let payload = Data(repeating: 0x7B, count: HelperProtocolInfo.maxFrameBytes)
        var decoder = FrameDecoder()
        decoder.append(try HelperFraming.encode(payload))
        #expect(try decoder.next() == payload)
    }

    @Test func oversizeLengthIsRefusedFromTheHeaderAlone() {
        var decoder = FrameDecoder()
        let length = UInt32(HelperProtocolInfo.maxFrameBytes + 1)
        decoder.append(Data([UInt8(length >> 24), UInt8((length >> 16) & 0xff), UInt8((length >> 8) & 0xff), UInt8(length & 0xff)]))
        #expect(throws: HelperProtocolError.self) { try decoder.next() }
        #expect(decoder.failure?.code == .frameTooLarge)
        // Nothing of the claimed payload was buffered.
        #expect(decoder.bufferedByteCount == 0)
    }

    @Test func hugeLengthIsRefused() {
        var decoder = FrameDecoder()
        decoder.append(Data([0xFF, 0xFF, 0xFF, 0xFF, 0x00]))
        let error = #expect(throws: HelperProtocolError.self) { try decoder.next() }
        #expect(error?.code == .frameTooLarge)
    }

    @Test func zeroLengthIsABadFrame() {
        var decoder = FrameDecoder()
        decoder.append(Data([0, 0, 0, 0]))
        let error = #expect(throws: HelperProtocolError.self) { try decoder.next() }
        #expect(error?.code == .badFrame)
    }

    @Test func aPoisonedDecoderKeepsFailing() throws {
        var decoder = FrameDecoder()
        decoder.append(Data([0xFF, 0xFF, 0xFF, 0xFF]))
        _ = try? decoder.next()
        decoder.append(try frame([1]))
        #expect(throws: HelperProtocolError.self) { try decoder.next() }
        #expect(decoder.bufferedByteCount == 0)
    }

    @Test func encodeRefusesOversizeAndEmpty() {
        #expect(throws: HelperProtocolError.self) { try HelperFraming.encode(Data(repeating: 0, count: HelperProtocolInfo.maxFrameBytes + 1)) }
        #expect(throws: HelperProtocolError.self) { try HelperFraming.encode(Data()) }
    }

    @Test func incompleteFrameWaits() throws {
        var decoder = FrameDecoder()
        decoder.append(try frame([1, 2, 3, 4]).dropLast())
        #expect(try decoder.next() == nil)
    }
}
