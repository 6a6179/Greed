import CryptoKit
import Foundation

/// Deterministic pseudo-random bytes, so two ends of a transfer can agree on the content without storing it.
public struct ByteGenerator: Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    /// The next `count` bytes of the stream.
    public mutating func next(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { raw in
            let words = count / 8
            let w = raw.bindMemory(to: UInt64.self)
            for i in 0..<words {
                // xorshift64*: fast and good enough to defeat accidental pattern matching in a relay.
                state ^= state >> 12
                state ^= state << 25
                state ^= state >> 27
                w[i] = state &* 0x2545_F491_4F6C_DD1D
            }
            var tail = count - words * 8
            var offset = words * 8
            while tail > 0 {
                state ^= state >> 12
                state ^= state << 25
                state ^= state >> 27
                var v = state &* 0x2545_F491_4F6C_DD1D
                let take = min(8, tail)
                for _ in 0..<take {
                    raw[offset] = UInt8(truncatingIfNeeded: v)
                    v >>= 8
                    offset += 1
                }
                tail -= take
            }
        }
        return data
    }

    /// Hex SHA-256 of the first `count` bytes of the stream for `seed`.
    public static func sha256(count: Int, seed: UInt64, chunk: Int = 1 << 20) -> String {
        var gen = ByteGenerator(seed: seed)
        var hasher = SHA256()
        var remaining = count
        while remaining > 0 {
            let n = min(chunk, remaining)
            hasher.update(data: gen.next(n))
            remaining -= n
        }
        return hex(hasher.finalize())
    }

    public static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
