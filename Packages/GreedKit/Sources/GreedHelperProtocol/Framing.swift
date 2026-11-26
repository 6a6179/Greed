import Foundation

/// 4-byte big-endian length, then that many bytes of JSON.
public enum HelperFraming {
    public static func encode(_ payload: Data) throws -> Data {
        guard !payload.isEmpty else { throw HelperProtocolError(.badFrame, "empty frame") }
        guard payload.count <= HelperProtocolInfo.maxFrameBytes else {
            throw HelperProtocolError(.frameTooLarge, "frame of \(payload.count) bytes exceeds \(HelperProtocolInfo.maxFrameBytes)")
        }
        var out = Data(capacity: payload.count + 4)
        let n = UInt32(payload.count)
        out.append(UInt8(truncatingIfNeeded: n >> 24))
        out.append(UInt8(truncatingIfNeeded: n >> 16))
        out.append(UInt8(truncatingIfNeeded: n >> 8))
        out.append(UInt8(truncatingIfNeeded: n))
        out.append(payload)
        return out
    }
}

/// Accumulates stream bytes and yields whole frames. A bad length poisons the decoder: the stream cannot be
/// resynchronised, so the caller must drop the connection. An oversize length is refused from the header alone, before
/// any of the payload is buffered.
public struct FrameDecoder: Sendable {
    private var buffer = Data()
    private var poisoned: HelperProtocolError?

    public init() {}

    public var bufferedByteCount: Int { buffer.count }

    public mutating func append(_ bytes: Data) {
        guard poisoned == nil else { return }
        buffer.append(bytes)
    }

    /// Returns the next whole frame, nil when more bytes are needed, or throws (and keeps throwing) on a bad length.
    public mutating func next() throws -> Data? {
        if let poisoned { throw poisoned }
        guard buffer.count >= 4 else { return nil }
        let base = buffer.startIndex
        let length = (Int(buffer[base]) << 24) | (Int(buffer[base + 1]) << 16) | (Int(buffer[base + 2]) << 8) | Int(buffer[base + 3])
        if length == 0 {
            throw poison(HelperProtocolError(.badFrame, "zero-length frame"))
        }
        if length > HelperProtocolInfo.maxFrameBytes {
            throw poison(HelperProtocolError(.frameTooLarge, "frame of \(length) bytes exceeds \(HelperProtocolInfo.maxFrameBytes)"))
        }
        guard buffer.count >= 4 + length else { return nil }
        let payload = Data(buffer[(base + 4)..<(base + 4 + length)])
        buffer = Data(buffer[(base + 4 + length)...])
        return payload
    }

    private mutating func poison(_ error: HelperProtocolError) -> HelperProtocolError {
        poisoned = error
        buffer.removeAll()
        return error
    }

    public var failure: HelperProtocolError? { poisoned }
}
