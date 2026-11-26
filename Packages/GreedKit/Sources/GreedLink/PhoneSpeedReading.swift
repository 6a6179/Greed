import Foundation

/// The phone's own download speed, read from a `POST /selftest` body. Only the `speed` object counts, and only when
/// it says it worked: a failed or empty download must never turn into a number.
public enum PhoneSpeedReading: Sendable, Equatable {
    case measured(mbps: Double, bytes: Int, seconds: Double, interface: String?, truncated: Bool)
    /// The phone tried and the test failed.
    case failed(String)
    /// The body has no `speed` object: an older phone app, or a self-test that was already running without one.
    case absent
    case unreadable

    private struct Body: Decodable {
        var speed: Speed?
    }

    private struct Speed: Decodable {
        var ok: Bool?
        var bytes: Int?
        var seconds: Double?
        var bytesPerSecond: Double?
        var interfaceName: String?
        var error: String?
        var truncated: Bool?
    }

    public init(selftestBody: [UInt8]) {
        guard let body = try? JSONDecoder().decode(Body.self, from: Data(selftestBody)) else {
            self = .unreadable
            return
        }
        guard let speed = body.speed else {
            self = .absent
            return
        }
        guard speed.ok == true, let bytes = speed.bytes, bytes > 0, let rate = speed.bytesPerSecond, rate > 0 else {
            self = .failed(speed.error ?? "no data")
            return
        }
        self = .measured(
            mbps: rate * 8 / 1_000_000, bytes: bytes, seconds: speed.seconds ?? 0,
            interface: speed.interfaceName, truncated: speed.truncated ?? false
        )
    }
}
