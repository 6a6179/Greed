/// Sliding-window throughput meter. Time is passed in (seconds on any monotonic clock) so it is deterministic in tests.
public struct ByteRateMeter: Sendable {
    public let window: Double
    private var samples: [(time: Double, bytes: UInt64)] = []
    private var firstSample: Double?
    public private(set) var totalBytes: UInt64 = 0

    public init(window: Double = 5) {
        precondition(window > 0)
        self.window = window
    }

    public mutating func record(_ bytes: UInt64, at time: Double) {
        if firstSample == nil { firstSample = time }
        totalBytes &+= bytes
        samples.append((time, bytes))
        prune(before: time - window)
    }

    /// Average bytes per second over the window ending at `time`. Until a full window has elapsed the divisor is the
    /// elapsed time (at least one second), so a young meter does not report an artificially low rate.
    public mutating func bytesPerSecond(at time: Double) -> Double {
        prune(before: time - window)
        guard let firstSample else { return 0 }
        let sum = samples.reduce(UInt64(0)) { $0 &+ $1.bytes }
        let span = max(1, min(window, time - firstSample))
        return Double(sum) / span
    }

    private mutating func prune(before cutoff: Double) {
        if let keep = samples.firstIndex(where: { $0.time > cutoff }) {
            if keep > 0 { samples.removeFirst(keep) }
        } else {
            samples.removeAll()
        }
    }
}
